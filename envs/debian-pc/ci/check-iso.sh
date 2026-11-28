#!/usr/bin/env bash
# build-iso.sh が作った ISO が、実機インストール前の回帰防止として、起動メニュー・preseed・同梱ファイルを期待どおり含むことを確認する。
# Linux と macOS（bash 3.2）の両方で動く。使い方: check-iso.sh [ISO のパス]
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
iso="${1:-${repo_root}/out/agent-env-debian-pc.iso}"
dir="$(mktemp -d)"
xorriso -osirrox on -indev "${iso}" \
  -extract /boot/grub/grub.cfg "${dir}/grub.cfg" \
  -extract /isolinux/isolinux.cfg "${dir}/isolinux.cfg" \
  -extract /install.amd/initrd.gz "${dir}/initrd.gz" \
  -ls /agent-env 2>/dev/null > "${dir}/files.txt"
for f in repo.bundle authorized_keys late-command.sh select-disk.sh mok-password; do grep -q "'${f}'" "${dir}/files.txt"; done
grep -q '^menuentry "agent-env: Automated install' "${dir}/grub.cfg"
grep -q '^set timeout=-1$' "${dir}/grub.cfg"
grep -qx 'default agentenv' "${dir}/isolinux.cfg"
grep -qx 'timeout 0' "${dir}/isolinux.cfg"
gzip -dc "${dir}/initrd.gz" > "${dir}/initrd" 2>/dev/null || true
grep -aq 'partman/early_command string sh /cdrom/agent-env/select-disk.sh' "${dir}/initrd"
grep -aqE 'user-password-crypted password [$]6[$][./A-Za-z0-9]+[$][./A-Za-z0-9]{86}$' "${dir}/initrd"
