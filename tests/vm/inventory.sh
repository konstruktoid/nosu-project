#!/usr/bin/env bash
#
# Print the setuid/setgid files, file capabilities and mounts of a freshly booted guest.
#
# Usage: tests/vm/run.sh sudo bash -s <tests/vm/inventory.sh >tests/vm/baseline.txt

set -Eeuo pipefail
shopt -s inherit_errexit

PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin'
export PATH
export LC_ALL=C

# Prunes only proc and sysfs, so every other mount including the snap squashfs images is searched.
walk() {
  find / \( -fstype proc -o -fstype sysfs \) -prune -o -type f "$@"
}

# Replaces values that differ between runs or image releases so the output can be diffed.
normalize() {
  sed -E \
    -e 's#/snap/([^/ ]+)/x?[0-9]+#/snap/\1/REV#g' \
    -e 's#/run/user/[0-9]+#/run/user/UID#g' \
    -e 's#([ ,])(size|nr_blocks|nr_inodes|uid|user_id|group_id|fd|pgrp|pipe_ino)=[^, ]+#\1\2=N#g' \
    -e 's#gid=[0-9]{4,}#gid=N#g'
}

package_of() {
  local path="$1" owner

  # dpkg may still record the path from before the /usr merge.
  if owner="$(dpkg-query --search "${path}" 2>/dev/null)" ||
    owner="$(dpkg-query --search "${path#/usr}" 2>/dev/null)"; then
    printf '%s\n' "${owner%%: *}"
  else
    printf '%s\n' '-'
  fi
}

list_setid() {
  local mode user group path package

  walk -perm /6000 -printf '%m\0%u\0%g\0%p\0' |
    while IFS= read -r -d '' mode &&
      IFS= read -r -d '' user &&
      IFS= read -r -d '' group &&
      IFS= read -r -d '' path; do
      package="$(package_of "${path}")"
      printf '%s %s:%s %s %s\n' "${mode}" "${user}" "${group}" "${path}" "${package}"
    done
}

# Shows how each snap-confine copy gets its privilege, including copies with neither bits nor caps.
list_snap_confine() {
  walk -name snap-confine -printf '%m %u:%g %p\n' -exec getcap -- {} \;
}

main() {
  local release setid caps confine mounts snaps

  snap wait system seed.loaded

  release="$(grep -E '^(ID|VERSION_ID)=' /etc/os-release | sort)"
  setid="$(list_setid | normalize | sort -k3)"
  caps="$(walk -exec getcap -- {} + | normalize | sort)"
  confine="$(list_snap_confine | normalize)"
  mounts="$(findmnt --raw --noheadings --output TARGET,FSTYPE,OPTIONS | normalize | sort)"
  snaps="$(snap list 2>/dev/null | awk 'NR > 1 { print $1 }' | sort)"

  printf '## release\n%s\n' "${release}"
  printf '\n## setuid and setgid files (mode owner path package)\n%s\n' "${setid}"
  printf '\n## file capabilities\n%s\n' "${caps}"
  printf '\n## snap-confine\n%s\n' "${confine}"
  printf '\n## mounts (target fstype options)\n%s\n' "${mounts}"
  printf '\n## snaps\n%s\n' "${snaps}"
}

# The script arrives on stdin, so nothing it runs may read from there.
main "$@" </dev/null
