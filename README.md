# NoSU - an Ubuntu system without setuid binaries

NoSU converts an Ubuntu 26.04 LTS server so that it has no setuid or setgid
files, and root is only reachable through `run0`, authenticated by `polkit`.

> **Note**
> This is a concept project, work in progress and not intended for production use.

## What the conversion does

`ansible/convert.yml` converts a stock server in place:

- Adds the given users to an administrator group, which a `polkit` rule makes
  the administrators. `run0` asks for the user's own password.
- Purges `sudo`, `sudo-rs` and with them the `ubuntu-minimal` metapackage, pins
  them so `apt` cannot install them again, and deletes `/etc/sudoers.d`. There
  is no `sudo` symlink to `run0`.
- Removes the setuid and setgid bits below `/usr` and `/opt` with
  `dpkg-statoverride`, so package upgrades keep them removed.
- Gives `newuidmap` and `newgidmap` file capabilities, which rootless Podman
  needs to map multiple UIDs, and restores them after `apt` runs `dpkg`.
- Adds `nosuid` to every filesystem in `fstab` except `/`, `/usr` and `/snap`,
  and bind mounts `/home` and `/var/tmp` onto themselves with `nosuid` when
  they have no entry. Entries that are not mounted are only edited.
- Stops before changing anything if a mount without `nosuid`, or `/home` or
  `/var/tmp`, is mounted without an `fstab` entry, for example by a `systemd`
  mount unit or a running rootful container. It ends by verifying that every
  mount except the exceptions below has `nosuid`.
- Also stops if a filesystem is mounted below a directory it would bind mount,
  if an `fstab` entry has an escaped field such as `\040`, or if `/usr` has
  `nosuid`.
- Installs and enables AppArmor and `auditd`; no additional AppArmor profiles
  are written.

### Exceptions

- `/` and a separate `/usr` are not given `nosuid`, as that also disables file
  capabilities. `/snap` is not either. `autofs` and `nsfs` mounts, which hold no
  files of their own, are not checked.
- These files have file capabilities: `newuidmap`, `newgidmap`, `ping`,
  `mtr-packet`, `gst-ptp-helper` and, with `snapd`, `snap-confine`.

### What stops working

- `passwd`, `chsh`, `chfn`, `chage`, `expiry`, `gpasswd`, `newgrp` and `su` no
  longer give a normal user any privilege. Administrators run them with `run0`,
  for example `run0 passwd alice`.
- Normal users cannot mount filesystems (`mount`, `umount`, `fusermount3`,
  `ntfs-3g`).
- Normal users cannot use `crontab`; use `systemd` user timers.
- `ssh-agent` loses the protection against being traced that its setgid bit
  gave it.

## Convert a server

The conversion removes `sudo`, so test it on a server you can rebuild. Every
administrator must already have a password, as the `root` account is locked; the
playbook stops before changing anything otherwise.

From a checkout of this repository on the server:

```sh
sudo apt-get update
sudo apt-get install ansible
sudo ansible-playbook -i 'localhost,' -c local \
  -e '{"nosu_admin_users": ["alice"]}' ansible/convert.yml
run0 systemctl reboot
```

`sudo` is gone once the playbook has finished, hence `run0` for the reboot.

- `nosu_admin_users` (required): existing users with a password. They are added
  to the administrator group.
- `nosu_admin_group` (default `wheel`): the group `polkit` treats as
  administrators.

### After package changes

After every `dpkg` run started by `apt`, `/usr/local/sbin/nosu-audit` makes `apt`
exit non-zero if a setuid or setgid file exists below `/usr` or `/opt`. The
packages are already installed at that point; run the playbook again with
`run0` to strip the bits. Running `dpkg` directly does not trigger the audit.

## Example: a Podman quadlet with an encrypted credential

`ansible/playbook.yml` uses `community.general.run0` as its `become_method` and
starts a web server as a rootless Podman quadlet. Its secret is encrypted with
the [`systemd_creds_encrypt` module](https://docs.ansible.com/ansible/latest/collections/community/general/systemd_creds_encrypt_module.html)
for a user unit; see
[System and Service Credentials](https://systemd.io/CREDENTIALS/).

On a converted server:

```sh
run0 ansible-playbook -i 'localhost,' -c local ansible/playbook.yml
run0 --user=container-nginx systemctl --user status nginx
curl -s http://127.0.0.1:8080
run0 --user=container-nginx podman logs nginx
```

The service starts again after a reboot. The secret on the index page is written
into the running container, so run the playbook again to restore it.

The test below uses the collections in Ubuntu's `ansible` package. It does not
cover the newer versions pinned in `ansible/requirements.yml`.

## Testing

```sh
tests/vm/test.sh
```

This boots throwaway Ubuntu 26.04 cloud images in `qemu` with KVM. Each runs the
conversion playbook twice and the Podman playbook with the collections from
`ansible/requirements.yml`, reboots and checks the result. The `default` run has
separate `/home` and `/var/tmp` filesystems and layouts the playbook must refuse.
The `separate-usr` run moves `/usr` to its own disk first and bind mounts `/home`
and `/var/tmp`. Name one to run only that.

It requires `qemu-system-x86_64`, `qemu-img`, `cloud-localds`, `gpgv`, `curl`,
`flock`, the OpenSSH client, the `ubuntu-keyring` package and read and write
access to `/dev/kvm`.

The `VM test` GitHub Actions workflow runs the same script on pull requests and
on pushes to `main`.

`tests/vm/run.sh` runs a single command in such a VM:

```sh
tests/vm/run.sh uname -a
tests/vm/run.sh sudo bash -s < guest-script.sh
```

As with `ssh`, the guest shell parses the command; standard input and the exit
status are passed through. The guest user `nosu` has passwordless `sudo`.

The image's signature and checksum are verified, and it is cached in
`~/.cache/nosu-vm`; old images are not removed. The defaults can be changed with
`VM_SSH_PORT` (2222), `VM_MEMORY` (4096 MiB), `VM_CPUS` (2), `VM_DISK` (20G),
`VM_BOOT_TIMEOUT` (300 seconds) and `VM_CACHE_DIR`. With `VM_AFTER_REBOOT` set,
each line of the variable runs in a new boot, and every command before it must
schedule that reboot. `VM_EXTRA_DISK` adds a blank disk of the given size.

`tests/vm/inventory.sh` lists the setuid and setgid files, file capabilities and
mounts of a guest; `tests/vm/baseline.txt` is its output for the stock image.

## `run0`

See [this thread from @poettering](https://mastodon.social/@pid_eins/112353324518585654)
and the [systemd changelog](https://github.com/systemd/systemd/releases/).
