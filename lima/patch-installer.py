#!/usr/bin/env python3
"""Patch 28allday/steamos-nvidia-installer.sh for an ARM64 build host.

The SteamOS recovery image is x86_64.  On an Apple Silicon Mac the Lima VM
is aarch64 and runs the x86_64 chroot tools (pacman, dkms, gcc, depmod,
ldconfig, systemctl) through Rosetta's binfmt_misc handler.  Rosetta needs
/proc inside the chroot; the upstream script mounts proc/sys/dev only for
its overlay build chroot, and later calls `chroot "$MNT" depmod` on the
plain image rootfs, which fails with:

    rosetta error: Unable to open /proc/self/exe: 2
    Trace/breakpoint trap (core dumped)

This patch mounts proc/sys/dev inside $MNT before that chroot section and
unmounts them again before the btrfs rootfs is flipped read-only.  It is a
no-op for x86_64 hosts and idempotent.

Usage: patch-installer.py path/to/steamos-nvidia-installer.sh
"""

import pathlib
import sys

MARKER = "arm64-host build (Lima + Rosetta)"
PATCH_SIGNATURE = 'mount -t proc proc "$MNT/proc"'

ANCHOR_BEFORE = (
    'log "Running depmod + ldconfig in the image"\n'
    'chroot "$MNT" depmod "$KVER"\n'
)
REPLACEMENT_BEFORE = '''log "Running depmod + ldconfig in the image"
# arm64-host build (Lima + Rosetta): x86_64 chroot binaries run through
# binfmt_misc/Rosetta, which needs /proc (plus /dev and /sys for tools) inside
# the chroot — same as the overlay build chroot above. No-op on x86_64 hosts.
mount -t proc proc "$MNT/proc"
mount --rbind /sys "$MNT/sys"; mount --make-rslave "$MNT/sys"
mount --rbind /dev "$MNT/dev"; mount --make-rslave "$MNT/dev"
chroot "$MNT" depmod "$KVER"
'''

ANCHOR_AFTER = (
    'log "Restoring btrfs read-only property"\n'
    'btrfs property set "$MNT" ro true\n'
)
REPLACEMENT_AFTER = '''# drop the chroot helper mounts added for the arm64/Rosetta path above
for _m in "$MNT/dev" "$MNT/sys" "$MNT/proc"; do
  mountpoint -q "$_m" 2>/dev/null && { umount -R "$_m" 2>/dev/null || umount -Rl "$_m" 2>/dev/null; }
done
log "Restoring btrfs read-only property"
btrfs property set "$MNT" ro true
'''


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    path = pathlib.Path(sys.argv[1])
    text = path.read_text()

    if MARKER in text or PATCH_SIGNATURE in text:
        print("patch-installer: already patched")
        return 0

    if ANCHOR_BEFORE not in text or ANCHOR_AFTER not in text:
        sys.stderr.write(
            "patch-installer: upstream steamos-nvidia-installer.sh changed "
            "(expected anchors not found).\n"
            "Check whether upstream now handles ARM64/Rosetta chroots by itself, "
            "or update lima/patch-installer.py.\n"
        )
        return 1

    text = text.replace(ANCHOR_BEFORE, REPLACEMENT_BEFORE, 1)
    text = text.replace(ANCHOR_AFTER, REPLACEMENT_AFTER, 1)
    path.write_text(text)
    print(f"patch-installer: patched {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
