#!/usr/bin/env bash
#
# Check a converted and rebooted guest. Runs as root; every failed check is reported.
#
# Usage: assert.sh default|separate-usr

set -Eeuo pipefail
shopt -s inherit_errexit extglob

PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
export PATH
export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive

readonly ADMIN='nosu'
readonly OTHER='nosu-other'
readonly CONTAINER_USER='container-nginx'
readonly PASSWORD_FILE="/home/${ADMIN}/admin-password"
# Matches container_secret in ansible/playbook.yml.
readonly SECRET='should_be_a_lookup_from_vault'
readonly NESTED='/usr/local/lib/nosu-nested'
# What polkit's text agent prints when it rejects the authentication.
readonly REJECTED='AUTHENTICATION FAILED'

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly here

failures=0
workdir=''

cleanup() {
  if [[ -n ${workdir} && -d ${workdir} ]]; then
    rm -rf -- "${workdir}"
  fi
  return 0
}

pass() {
  printf 'ok: %s\n' "$1"
}

fail() {
  printf 'FAIL: %s\n' "$1"
  failures=$((failures + 1))
}

# Reports success when the second argument, a list of offending items, is empty.
expect_empty() {
  if [[ -z $2 ]]; then
    pass "$1"
  else
    fail "$1"
    printf '%s\n' "$2"
  fi
}

# Skips /snap, which is exempt, and the directories only reachable through nosuid bind mounts.
walk() {
  find / \( -fstype proc -o -fstype sysfs -o -path /snap -o -path /home -o -path /var/tmp \) -prune \
    -o -type f "$@"
}

check_files() {
  local found caps

  found="$(walk -perm /6000 -print)"
  expect_empty 'no setuid or setgid files' "${found}"

  caps="$(walk -exec getcap -- {} +)"
  found="$(awk '$1 !~ "^/usr/(bin/(ping|mtr-packet|newuidmap|newgidmap)|lib/snapd/snap-confine|lib/.*/gst-ptp-helper)$"' \
    <<<"${caps}")"
  expect_empty 'file capabilities only on allowlisted files' "${found}"

  found="$(getcap /usr/bin/newuidmap /usr/bin/newgidmap)"
  if [[ ${found} == $'/usr/bin/newuidmap cap_setuid=ep\n/usr/bin/newgidmap cap_setgid=ep' ]]; then
    pass 'ID mapping helpers have their capabilities'
  else
    fail "ID mapping helper capabilities: ${found}"
  fi
}

# Arguments: mount points the scenario must have besides the common ones
check_mounts() {
  local mounts found target

  mounts="$(findmnt --raw --noheadings --output TARGET,FSTYPE,OPTIONS)"
  found="$(awk '$1 != "/" && $1 != "/usr" && $1 !~ "^/snap/" && $2 != "autofs" && "," $3 "," !~ ",nosuid,"' <<<"${mounts}")"
  expect_empty 'every mount except /, /usr, /snap and autofs is nosuid' "${found}"

  for target in /boot /boot/efi /home /var/tmp "$@"; do
    if findmnt --mountpoint "${target}" >/dev/null; then
      pass "${target} is a mount point"
    else
      fail "${target} is not a mount point"
    fi
  done
}

check_sudo() {
  local package state

  for package in sudo sudo-rs; do
    state="$(dpkg-query --show --showformat='${db:Status-Status}' "${package}" 2>/dev/null)" || state=''
    if [[ ${state} == '' || ${state} == 'not-installed' ]]; then
      pass "${package} is not installed"
    else
      fail "${package} is ${state}"
    fi
    if apt-get install --simulate "${package}" >/dev/null 2>&1; then
      fail "${package} is installable"
    else
      pass "${package} is not installable"
    fi
  done
}

# Arguments: description, expected outcome (granted or denied), user, password file
check_run0() {
  local status=0

  python3 -I "${here}/run0.py" "$4" runuser -u "$3" -- run0 true >"${workdir}/run0.log" 2>&1 || status=$?
  if [[ $2 == 'granted' && ${status} -eq 0 ]] ||
    { [[ $2 == 'denied' && ${status} -ne 0 ]] && grep -qF "${REJECTED}" "${workdir}/run0.log"; }; then
    pass "$1"
  else
    fail "$1 (status ${status})"
    cat -- "${workdir}/run0.log"
  fi
}

check_authentication() {
  local password

  password="$(head -c 24 /dev/urandom | base64)"
  printf '%s\n' "${password}" >"${workdir}/other-password"
  useradd --create-home "${OTHER}"
  printf '%s:%s\n' "${OTHER}" "${password}" | chpasswd

  check_run0 'run0 accepts the administrator password' granted "${ADMIN}" "${PASSWORD_FILE}"
  check_run0 'run0 rejects a wrong administrator password' denied "${ADMIN}" "${workdir}/other-password"
  check_run0 'run0 rejects another user with their password' denied "${OTHER}" "${workdir}/other-password"

  if runuser -u "${ADMIN}" -- run0 --no-ask-password true >/dev/null 2>&1; then
    fail 'run0 granted root without authentication'
  else
    pass 'run0 needs authentication'
  fi
}

as_container_user() {
  run0 --user="${CONTAINER_USER}" --pipe -- "$@" </dev/null
}

check_podman() {
  local value='' map='' deadline=$((SECONDS + 180))

  until value="$(as_container_user podman exec nginx cat /var/tmp/web 2>"${workdir}/podman.log")"; do
    if ((SECONDS >= deadline)); then
      fail 'the quadlet container is not running after the reboot'
      cat -- "${workdir}/podman.log"
      as_container_user systemctl --user status nginx.service --no-pager || true
      return 0
    fi
    sleep 5
  done

  if [[ ${value} == "${SECRET}" ]]; then
    pass 'the container reads the user-scoped credential after the reboot'
  else
    fail 'the credential in the container does not match'
  fi

  map="$(as_container_user podman exec nginx cat /proc/self/uid_map)"
  if (($(wc -l <<<"${map}") > 1)); then
    pass 'the container maps multiple UIDs'
  else
    fail "single UID mapping: ${map}"
  fi
}

# Any status passes: the page is gone after the reboot, so nginx answers 403 on the URL given in README.md.
check_published_port() {
  local status

  status="$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 10 \
    --retry 5 --retry-delay 2 --retry-all-errors http://127.0.0.1:8080)" || true
  if [[ ${status} == [1-5][0-9][0-9] ]]; then
    pass 'the web server answers on the published port'
  else
    fail "no HTTP response on the published port (status ${status})"
  fi
}

# The audit must also search filesystems mounted below the directories it is given.
check_nested_audit() {
  local status=0

  mkdir -- "${NESTED}"
  mount -t tmpfs tmpfs "${NESTED}"
  install -m 4755 /usr/bin/true "${NESTED}/setuid"
  nosu-audit /usr /opt >"${workdir}/nested.log" 2>&1 || status=$?
  umount -- "${NESTED}"
  rmdir -- "${NESTED}"

  if ((status != 0)) && grep -qF "${NESTED}/setuid" "${workdir}/nested.log"; then
    pass 'the audit searches nested filesystems'
  else
    fail "the audit missed a nested filesystem (status ${status})"
  fi
}

check_symlink_audit() {
  local status=0

  mkdir -- "${workdir}/target"
  ln -s -- "${workdir}/target" "${workdir}/link"
  install -m 4755 /usr/bin/true "${workdir}/target/setuid"
  nosu-audit "${workdir}/link" >"${workdir}/symlink.log" 2>&1 || status=$?
  rm -- "${workdir}/target/setuid"

  if ((status != 0)) && grep -qF "${workdir}/link/setuid" "${workdir}/symlink.log"; then
    pass 'the audit follows a symlinked path'
  else
    fail "the audit missed a symlinked path (status ${status})"
  fi
}

# tests/vm/convert.sh moved these directories to their own filesystems before the conversion.
check_loop_filesystems() {
  local target source

  for target in /home /var/tmp; do
    # A self-bind of the old directory would name the root device here instead.
    source="$(findmnt --noheadings --output SOURCE --mountpoint "${target}")"
    if [[ ${source} == /dev/loop+([0-9]) ]]; then
      pass "${target} is still its own filesystem"
    else
      fail "${target} is mounted from ${source}"
    fi
  done
}

# tests/vm/separate-usr.sh moved /usr to the extra disk before the conversion.
check_separate_usr() {
  local source device options

  source="$(findmnt --noheadings --output SOURCE --mountpoint /usr)"
  device="$(readlink -f /dev/disk/by-id/virtio-nosuextra)"
  options="$(findmnt --noheadings --output OPTIONS --mountpoint /usr)"
  if [[ ${source} == "${device}" && ",${options}," != *,nosuid,* ]]; then
    pass '/usr is on its own disk without nosuid'
  else
    fail "/usr is mounted from ${source} with ${options}"
  fi
}

# Installs a package with a setuid file; apt must then report the failed audit.
check_audit() {
  local package='nosu-audit-test' status=0

  mkdir -p -- "${workdir}/${package}/DEBIAN" "${workdir}/${package}/usr/bin"
  printf 'Package: %s\nVersion: 1\nArchitecture: all\nMaintainer: nosu\nDescription: audit test\n' \
    "${package}" >"${workdir}/${package}/DEBIAN/control"
  install -m 4755 /usr/bin/true "${workdir}/${package}/usr/bin/${package}"
  chmod -R go+rX -- "${workdir}"
  dpkg-deb --root-owner-group --build "${workdir}/${package}" "${workdir}/${package}.deb" >/dev/null
  # The staged copy is itself setuid and would fail the later file checks.
  rm -rf -- "${workdir:?}/${package}"

  apt-get install --assume-yes "${workdir}/${package}.deb" >"${workdir}/audit.log" 2>&1 || status=$?
  if ((status != 0)) && grep -qF "/usr/bin/${package}" "${workdir}/audit.log"; then
    pass 'apt fails and names a newly installed setuid file'
  else
    fail "apt did not flag the setuid file (status ${status})"
    cat -- "${workdir}/audit.log"
  fi

  if apt-get purge --assume-yes "${package}" >"${workdir}/audit.log" 2>&1; then
    pass 'apt succeeds once the file is removed'
  else
    fail 'apt still fails after removing the file'
    cat -- "${workdir}/audit.log"
  fi
}

# Replacing the helpers drops their capabilities, so the apt hook has to restore them.
check_reinstall() {
  if apt-get install --assume-yes --reinstall uidmap >"${workdir}/reinstall.log" 2>&1; then
    pass 'reinstalling uidmap passes the audit'
  else
    fail 'reinstalling uidmap failed'
    cat -- "${workdir}/reinstall.log"
  fi
  check_files
}

# A newer version of a package, repacked from the current one, as no real upgrade is available.
check_upgrade() {
  local version listing now
  local -a debs

  version="$(dpkg-query --show --showformat='${Version}' uidmap)+nosutest"
  (cd -- "${workdir}" && apt-get download uidmap) >"${workdir}/upgrade.log" 2>&1
  debs=("${workdir}"/uidmap_*.deb)
  listing="$(dpkg-deb --contents "${debs[0]}")"
  dpkg-deb --raw-extract "${debs[0]}" "${workdir}/upgrade"
  sed -i "s/^Version: .*/Version: ${version}/" "${workdir}/upgrade/DEBIAN/control"
  dpkg-deb --build "${workdir}/upgrade" "${workdir}/upgraded.deb" >/dev/null
  # The extracted helpers are setuid and would fail the file checks.
  rm -rf -- "${workdir:?}/upgrade"

  if apt-get install --assume-yes "${workdir}/upgraded.deb" >"${workdir}/upgrade.log" 2>&1; then
    now="$(dpkg-query --show --showformat='${Version}' uidmap)"
  else
    now='failed'
    cat -- "${workdir}/upgrade.log"
  fi
  # The check means nothing unless the package ships a setuid helper.
  if [[ ${now} == "${version}" ]] && grep -qE '^-rws.*/newuidmap$' <<<"${listing}"; then
    pass 'upgrading uidmap passes the audit'
  else
    fail "uidmap upgrade: version ${now}, expected ${version}"
  fi
  check_files
}

main() {
  local scenario="${1:?scenario}"

  trap cleanup EXIT
  workdir="$(mktemp -d)"

  check_files
  if [[ ${scenario} == 'default' ]]; then
    check_mounts /srv
    check_loop_filesystems
  else
    check_mounts /usr
    check_separate_usr
  fi
  check_sudo
  check_authentication
  check_podman
  check_published_port
  check_nested_audit
  check_symlink_audit
  check_audit
  check_reinstall
  check_upgrade

  if ((failures > 0)); then
    printf '%d check(s) failed\n' "${failures}"
    return 1
  fi
  printf 'all checks passed\n'
}

# run0 gives this script a terminal, so keep every command away from it.
main "$@" </dev/null
