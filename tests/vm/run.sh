#!/usr/bin/env bash
#
# Boot a throwaway Ubuntu 26.04 cloud image in qemu/KVM and run one command in it over SSH.
#
# Usage: tests/vm/run.sh [COMMAND [ARG...]]
#        tests/vm/run.sh sudo bash -s < guest-script.sh
#
# As with ssh, the guest shell parses COMMAND; stdin and the exit status are passed through.
# VM_AFTER_REBOOT holds one command per line, each run in a new boot; every earlier command schedules the reboot.
# VM_EXTRA_DISK adds a blank disk of that size, found in the guest as /dev/disk/by-id/virtio-nosuextra.
# Also: VM_SSH_PORT, VM_MEMORY (MiB), VM_CPUS, VM_DISK, VM_BOOT_TIMEOUT (seconds), VM_CACHE_DIR.

set -Eeuo pipefail
shopt -s inherit_errexit

export LC_ALL=C
umask 077

readonly PROGNAME="${0##*/}"
readonly IMAGE_URL='https://cloud-images.ubuntu.com/releases/resolute/release'
readonly IMAGE_NAME='ubuntu-26.04-server-cloudimg-amd64.img'
readonly KEYRING='/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg'
readonly GUEST_USER='nosu'
readonly BOOT_ID='/proc/sys/kernel/random/boot_id'

readonly SSH_PORT="${VM_SSH_PORT:-2222}"
readonly MEMORY="${VM_MEMORY:-4096}"
readonly CPUS="${VM_CPUS:-2}"
readonly DISK="${VM_DISK:-20G}"
readonly BOOT_TIMEOUT="${VM_BOOT_TIMEOUT:-300}"
readonly EXTRA_DISK="${VM_EXTRA_DISK:-}"
readonly AFTER_REBOOT="${VM_AFTER_REBOOT:-}"
readonly CACHE_DIR="${VM_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME}/.cache}/nosu-vm}"

# Script scope because the EXIT trap runs after main has returned.
workdir=''
qemu_pid=''
base_image=''
ssh_opts=()

err() {
  printf '%s: %s\n' "${PROGNAME}" "$*" >&2
}

cleanup() {
  if [[ -n ${qemu_pid} ]]; then
    kill "${qemu_pid}" 2>/dev/null || true
    wait "${qemu_pid}" 2>/dev/null || true
    qemu_pid=''
  fi
  if [[ -n ${workdir} && -d ${workdir} ]]; then
    rm -rf -- "${workdir}"
  fi
  return 0
}

on_signal() {
  local sig="$1"
  cleanup
  trap - EXIT "${sig}"
  kill -s "${sig}" -- "$$"
}

check_requirements() {
  local cmd
  for cmd in cloud-localds curl flock gpgv qemu-img qemu-system-x86_64 sha256sum ssh ssh-keygen; do
    if ! command -v "${cmd}" >/dev/null; then
      err "missing command: ${cmd}"
      return 1
    fi
  done
  if [[ ! -r ${KEYRING} ]]; then
    err "missing keyring: ${KEYRING} (package ubuntu-keyring)"
    return 1
  fi
  if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    err '/dev/kvm is not readable and writable; join group kvm or adjust the CI runner'
    return 1
  fi
  if [[ ! ${SSH_PORT} =~ ^[0-9]{1,5}$ || ! ${BOOT_TIMEOUT} =~ ^[0-9]{1,5}$ ]]; then
    err 'VM_SSH_PORT and VM_BOOT_TIMEOUT must be integers'
    return 64
  fi
}

download() {
  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
    --retry 3 --output "$2" -- "$1"
}

# Sets base_image to a cached image whose checksum matches the signed SHA256SUMS.
fetch_image() {
  local lock_fd expected actual partial

  mkdir -p -- "${CACHE_DIR}"
  exec {lock_fd}>"${CACHE_DIR}/.lock"
  flock "${lock_fd}"

  download "${IMAGE_URL}/SHA256SUMS" "${workdir}/SHA256SUMS"
  download "${IMAGE_URL}/SHA256SUMS.gpg" "${workdir}/SHA256SUMS.gpg"
  if ! gpgv --quiet --keyring "${KEYRING}" \
    "${workdir}/SHA256SUMS.gpg" "${workdir}/SHA256SUMS" 2>"${workdir}/gpgv.log"; then
    cat -- "${workdir}/gpgv.log" >&2
    err 'SHA256SUMS signature verification failed'
    return 1
  fi

  expected="$(awk -v name="*${IMAGE_NAME}" '$2 == name { print $1 }' "${workdir}/SHA256SUMS")"
  if [[ ! ${expected} =~ ^[0-9a-f]{64}$ ]]; then
    err "no checksum for ${IMAGE_NAME} in SHA256SUMS"
    return 1
  fi

  # Named by checksum so a newer release never replaces an image a running VM uses.
  base_image="${CACHE_DIR}/${expected}.img"
  partial="${base_image}.part"
  if [[ ! -f ${base_image} ]]; then
    err "downloading ${IMAGE_NAME}"
    download "${IMAGE_URL}/${IMAGE_NAME}" "${partial}"
    mv -- "${partial}" "${base_image}"
  fi

  actual="$(sha256sum -- "${base_image}")"
  if [[ ${actual%% *} != "${expected}" ]]; then
    rm -f -- "${base_image}"
    err 'image checksum mismatch; removed the cached copy'
    return 1
  fi

  exec {lock_fd}>&-
}

# Generates throwaway client and host keys so the guest is authenticated on first contact.
make_seed() {
  local client_pub host_pub host_key

  ssh-keygen -q -t ed25519 -N '' -C client -f "${workdir}/client_key"
  ssh-keygen -q -t ed25519 -N '' -C host -f "${workdir}/host_key"
  client_pub="$(<"${workdir}/client_key.pub")"
  host_pub="$(<"${workdir}/host_key.pub")"
  host_key="$(sed 's/^/    /' "${workdir}/host_key")"

  printf '[127.0.0.1]:%s %s\n' "${SSH_PORT}" "${host_pub}" >"${workdir}/known_hosts"
  printf 'instance-id: nosu-test\nlocal-hostname: nosu\n' >"${workdir}/meta-data"
  cat >"${workdir}/user-data" <<USERDATA
#cloud-config
ssh_deletekeys: true
ssh_keys:
  ed25519_private: |
${host_key}
  ed25519_public: ${host_pub}
users:
  - name: ${GUEST_USER}
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    ssh_authorized_keys:
      - ${client_pub}
USERDATA

  cloud-localds "${workdir}/seed.img" "${workdir}/user-data" "${workdir}/meta-data"

  ssh_opts=(
    -F /dev/null
    -i "${workdir}/client_key"
    -p "${SSH_PORT}"
    -o IdentitiesOnly=yes
    -o IdentityAgent=none
    -o BatchMode=yes
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile="${workdir}/known_hosts"
    -o GlobalKnownHostsFile=/dev/null
    -o ConnectTimeout=5
    -o ServerAliveInterval=5
    -o ServerAliveCountMax=6
    -o LogLevel=ERROR
  )
}

boot_vm() {
  local -a extra=()

  if [[ -n ${EXTRA_DISK} ]]; then
    qemu-img create -q -f qcow2 "${workdir}/extra.qcow2" "${EXTRA_DISK}"
    extra=(
      -drive "file=${workdir}/extra.qcow2,if=none,id=extra,format=qcow2"
      # A high PCI slot, as the firmware boots from the first disk.
      -device 'virtio-blk-pci,drive=extra,serial=nosuextra,addr=0x10'
    )
  fi

  qemu-img create -q -f qcow2 -b "${base_image}" -F qcow2 "${workdir}/disk.qcow2" "${DISK}"

  qemu-system-x86_64 \
    -enable-kvm -cpu host -m "${MEMORY}" -smp "${CPUS}" \
    -display none -monitor none -serial "file:${workdir}/console.log" \
    -drive "file=${workdir}/disk.qcow2,if=virtio,format=qcow2" \
    -drive "file=${workdir}/seed.img,if=virtio,format=raw" \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
    -device virtio-net-pci,netdev=net0 \
    "${extra[@]}" \
    </dev/null 2>"${workdir}/qemu.log" &
  qemu_pid=$!
}

guest() {
  # The caller's command is meant to be parsed by the guest shell, as documented above.
  # shellcheck disable=SC2029
  ssh "${ssh_opts[@]}" "${GUEST_USER}@127.0.0.1" "$@"
}

boot_failure() {
  err "$1; qemu messages and last console lines:"
  cat -- "${workdir}/qemu.log" >&2 || true
  if [[ -f ${workdir}/console.log ]]; then
    tail -n 40 -- "${workdir}/console.log" >&2
  fi
  return 1
}

wait_for_vm() {
  local deadline=$((SECONDS + BOOT_TIMEOUT))

  until guest -n true 2>/dev/null; do
    if ! kill -0 "${qemu_pid}" 2>/dev/null; then
      boot_failure 'qemu exited before SSH was reachable'
      return 1
    fi
    if ((SECONDS >= deadline)); then
      boot_failure "SSH not reachable within ${BOOT_TIMEOUT}s"
      return 1
    fi
    sleep 2
  done

  if ! guest -n "timeout ${BOOT_TIMEOUT} cloud-init status --wait --long" >"${workdir}/cloud-init.log"; then
    cat -- "${workdir}/cloud-init.log" >&2
    boot_failure 'cloud-init did not finish cleanly'
    return 1
  fi
}

# Waits until the guest reports a boot ID other than the given one.
wait_for_reboot() {
  local before="$1" now=''
  local deadline=$((SECONDS + BOOT_TIMEOUT))

  until now="$(guest -n cat "${BOOT_ID}" 2>/dev/null)" && [[ ${now} != "${before}" ]]; do
    if ! kill -0 "${qemu_pid}" 2>/dev/null; then
      boot_failure 'qemu exited during the reboot'
      return 1
    fi
    if ((SECONDS >= deadline)); then
      boot_failure "no new boot within ${BOOT_TIMEOUT}s"
      return 1
    fi
    sleep 2
  done
}

main() {
  local -a command=("$@") later=()
  local status=0
  local boot_id='' step

  if ((${#command[@]} == 0)); then
    command=(uname -a)
  fi

  check_requirements

  trap cleanup EXIT
  trap 'on_signal INT' INT
  trap 'on_signal TERM' TERM
  # Not TMPDIR's usual /tmp: the disk overlay can outgrow a tmpfs.
  workdir="$(mktemp -d "${TMPDIR:-/var/tmp}/nosu-vm.XXXXXXXX")"

  fetch_image
  make_seed
  boot_vm
  wait_for_vm

  if [[ -n ${AFTER_REBOOT} ]]; then
    mapfile -t later < <(printf '%s' "${AFTER_REBOOT}")
    boot_id="$(guest -n cat "${BOOT_ID}")"
  fi
  guest "${command[@]}" || status=$?
  for step in "${later[@]}"; do
    if ((status != 0)); then
      break
    fi
    wait_for_reboot "${boot_id}"
    wait_for_vm
    boot_id="$(guest -n cat "${BOOT_ID}")"
    guest -n "${step}" || status=$?
  done
  return "${status}"
}

main "$@"
