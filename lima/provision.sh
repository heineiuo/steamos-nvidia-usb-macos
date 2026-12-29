#!/bin/bash
# Runs inside the Arch Linux ARM Lima VM as root (once).
# Upgrades the monthly cloud image and installs the host-side tools that
# 28allday/steamos-nvidia-installer.sh needs (losetup, btrfs-progs, rsync,
# curl, kmod, zstd, python3, readelf, ...), plus lbzip2/git for this wrapper.
set -euxo pipefail

if [ -f /etc/steamos-nvidia-builder.provisioned ]; then
  echo "already provisioned"
  exit 0
fi

# The upstream cloud image may ship a stale keyring, so refresh the keyring
# first with signature checks off, then populate and run a full upgrade.
# Packages still come from the Arch Linux ARM HTTPS/HTTP mirrors.
cp -a /etc/pacman.conf /etc/pacman.conf.orig
sed -i 's/^SigLevel.*/SigLevel = Never/' /etc/pacman.conf
pacman -Syy --noconfirm
pacman -S --noconfirm --needed archlinuxarm-keyring
pacman-key --init
pacman-key --populate archlinuxarm
pacman -Su --noconfirm --needed
cp -a /etc/pacman.conf.orig /etc/pacman.conf

pacman -S --noconfirm --needed \
  base-devel git lbzip2 file \
  btrfs-progs rsync curl kmod zstd python binutils util-linux \
  tar findutils gawk sed grep coreutils

# Lima registers Rosetta's x86_64 binfmt handler when --rosetta is used.
grep -q enabled /proc/sys/fs/binfmt_misc/rosetta

touch /etc/steamos-nvidia-builder.provisioned
echo "provision OK: $(uname -r) $(uname -m)"
