# Notes — pitfalls and how things work

**English** | [简体中文](NOTES_zh.md)

This document records what actually happened when moving `28allday/steamos-nvidia-installer` to macOS (Apple Silicon) and how each issue was solved. The measurements come from one complete run on 2026-12-29 on macOS 27.3.1 / Apple M1 / 16 GB.

## 1. The VM: why Arch Linux ARM + vz + Rosetta

- The upstream script needs Linux + root (loop devices, mount, overlayfs, chroot), which macOS does not have.
- The alternative is a full x86_64 VM under QEMU TCG (native chroot, no Rosetta), but compiling the NVIDIA kernel module under TCG is unusably slow. Only the user space inside the SteamOS image is x86_64, so **an aarch64 VM + Rosetta binfmt** is much faster.
- Lima's bundled `template://archlinux` points to the 2022 `mcginty/arch-boxes-arm` cloud image on aarch64. Under `vz` the instance stopped right after start (`vz driver state stopped`, `serialv.log` empty).
- Switched to the monthly Arch Linux ARM aarch64 cloud image from [SuperGregM/archlinux-arm-lima](https://github.com/SuperGregM/archlinux-arm-lima) (cloud-init + sshd + systemd-networkd). It boots under `vz` in about 20 seconds.
- Lima 1.2.1's own downloader hit `unexpected EOF` mid-way on the GitHub release asset, so the script first downloads the cloud image with `curl -C - --retry` to a local file and lets Lima load it from that path.
- The first `limactl create` also downloads nerdctl (for the containerd integration); this project does not use containers, so it can be ignored.

VM configuration (`lima/archlinux-arm.yaml`): `cpus: 4`, `memory: 8GiB`, `disk: 80GiB`, `vmType: vz`, `rosetta: {enabled: true, binfmt: true}`, default mounts (`~` read-only + `/tmp/lima` writable).

## 2. Rosetta and `/proc` inside the chroot

With `--rosetta` on a vz instance, Lima registers a binfmt handler:

```
$ cat /proc/sys/fs/binfmt_misc/rosetta
enabled
interpreter /mnt/lima-rosetta/rosetta
flags: OCF
offset 0
magic 7f454c4602010100000000000000000002003e00
```

- Running a static x86_64 busybox directly in the VM: works (prints `x86_64`).
- Running `pacman` / `gcc` / `dkms` inside the overlayed build chroot: works — upstream mounts `/proc`, `/sys`, `/dev` for that chroot.
- But upstream later runs, against the **image rootfs itself** (`$MNT`, with no `/proc` mounted):

  ```
  chroot "$MNT" depmod "$KVER"
  chroot "$MNT" ldconfig
  chroot "$MNT" systemctl enable ...
  chroot "$MNT" readlink -f /usr/bin/steam
  ```

  The first `chroot "$MNT" depmod` fails immediately:

  ```
  rosetta error: Unable to open /proc/self/exe: 2
   ./steamos-nvidia-installer.sh: line 551: 28591 Trace/breakpoint trap (core dumped) chroot "$MNT" depmod "$KVER"
  ```

- Minimal reproduction: in a chroot containing only the static x86_64 busybox, without proc mounted → the same error (exit code 133/SIGTRAP); after `mount -t proc proc $ROOT/proc` → works.
- So `lima/patch-installer.py` makes two insertions (mount `proc`/`sys`/`dev` after `log "Running depmod + ldconfig in the image"`, unmount them before `btrfs property set "$MNT" ro true`). It is idempotent and harmless on x86_64 hosts.
- Detail: `$MNT/dev` and `$MNT/sys` are mounted with `mount --rbind` + `--make-rslave` and cleaned up with `umount -R` (same as upstream's overlay chroot cleanup).
- Upstream's resume logic (an existing nvidia.ko in the overlay upper plus a matching `pacman -Q nvidia-utils` version) kicks in when rerunning after the fix: the second run skips the ~15 minute DKMS compile.

### Actual timings (Rosetta, M1, 4 vCPU)

| Phase | Time |
|---|---|
| Fetching/installing nvidia packages (~490 MB) + image glibc scan | 1–2 min |
| chroot keyring + headers + dkms install | ~1 min |
| DKMS build of nvidia-open 620.85.02 (of which ~300 s are kernel conftest checks, ~1 per second) | ~15 min |
| Copying the driver payload (~1.6 GB written into btrfs zstd) | 1–2 min |
| Patch/finish/sanity checks | <1 min |
| Second run (reuses overlay: copy + payload only) | ~2.5 min |

## 3. macOS TCC: "Operation not permitted" writing `/dev/rdisk*`

Symptom: writing the USB drive fails even as root:

```
dd: /dev/rdisk4: Operation not permitted
```

Investigation:

- As root, `python3` on `/dev/rdisk4` and `/dev/disk4` gets `EPERM` for `O_RDONLY` / `O_WRONLY` / `O_RDWR` — even read-only is denied.
- The unified log has the real reason (`/usr/bin/log show --info`):

  ```
  kernel: System Policy: Python(45921) deny(1) file-read-data /dev/rdisk4
  kernel: System Policy: Python(45921) deny(1) file-write-data /dev/rdisk4
  kernel: System Policy: dd(45931) deny(1) file-read-data /dev/rdisk4
  kernel: System Policy: dd(45931) deny(1) file-write-data /dev/rdisk4
  ```

  That is TCC's System Policy, not Unix permission bits (not being in the `operator` group only affects the non-root `EACCES`).
- Root obtained through `osascript`'s `do shell script ... with administrator privileges` is denied the same way: TCC decides by "responsible process" (the app that made the request), not the binary.
- Looking at the TCC database (`/Library/Application Support/com.apple.TCC/TCC.db`, system DB) for `kTCCServiceSystemPolicyAllFiles` showed **`com.apple.Terminal` already allowed (auth_value=2)**.
- Running the same `sudo dd ...` inside a **Terminal.app** window: works. The log shows `uid=0(root)` and `RDONLY/WRONLY/RDWR` on `/dev/rdisk4` all OK.
- Another TCC trap: a root child process reading `~/Downloads/...img` also gets `Operation not permitted` (Downloads is a protected folder). Fix: `cp -c` (APFS clone — instant, no extra space) to `/Users/Shared/` and write from there. (In this project the root script inside Terminal reads `~/Downloads` directly — not blocked because Terminal has Full Disk Access. Recorded here for reference.)

Implementation (`root_or_terminal` in `steamos-nvidia-usb-macos.sh`): with a TTY, `exec sudo`; without a TTY (IDE/agent), generate a `.command` file, open it with `open -a Terminal`, wait for its rc file, and mirror the `tee`d log to the current terminal. If Terminal lacks the permission too (other machines), the script probes it and prints the System Settings → Privacy & Security → Full Disk Access instructions.

## 4. Whole-disk sha256 mismatch after writing (Spotlight metadata)

- `dd` reported `8120172544 bytes transferred in 343.642132 secs (23629735 bytes/sec)`, exit code 0; the partition table is already the SteamOS layout (esp / efi-A / rootfs-A / var-A / home + 22.9 GB free).
- But the sha256 of the first 8,120,172,544 bytes read back differed from the image.
- Cause: after the write, macOS DiskArbitration auto-mounted the `efi-A` partition (`/dev/disk4s2`, volume name `efi`, FAT32, mounted with the `fskit` filesystem driver) and Spotlight / fseventsd immediately wrote `.Spotlight-V100/` and `.fseventsd/`.
- After handling it:
  - The 6 original files in the efi partition (`EFI/steamos/grub.cfg`, `EFI/steamos/grubx64.efi`, `SteamOS/partsets/{A,all,self,shared}`) have sha256 values identical to the same files in the image's `efi-A` partition;
  - Remove `.Spotlight-V100` and `.fseventsd`, then `diskutil unmountDisk force`;
  - sha256 over two ranges — 64 MiB (GPT + esp) and `[192 MiB, end)` (rootfs-A + var-A + home) — matches the image exactly.
- Partition offsets (parsed from the image GPT; `lib/verify_flash.py` parses the same way):

  | # | Name | Start byte | Size | Type |
  |---|---|---|---|---|
  | 1 | esp | 17,408 | 67,091,456 | EFI System |
  | 2 | efi-A | 67,108,864 | 134,217,728 | Microsoft Basic Data (FAT32) |
  | 3 | rootfs-A | 335,544,320 | 5,368,709,120 | Linux x86-64 root (btrfs) |
  | 4 | var-A | 5,704,253,440 | 268,435,456 | Linux /var |
  | 5 | home | 5,972,688,896 | 2,147,466,752 | Linux /home (ext4) |

- The logic in `lib/verify_flash.py`: compare the whole-disk sha256 first; if it differs, try excluding each GPT partition that looks like FAT and compare every byte outside it (`flash` passes the cleaned partition number as an `--exclude` hint to avoid scanning 8 GB several times). If that matches, print the explanation.

## 5. Miscellaneous

- **Loop device AUTOCLEAR**: after the script's `losetup -d /dev/loop0` (exit 0), `losetup -l` still showed `AUTOCLEAR 1` with the backing file as `(deleted)`; a VM restart releases it. Does not affect usage.
- **Arch Linux ARM cloud image keyring**: the monthly image's keyring can be stale. `lima/provision.sh` temporarily turns off signature checks to install the current `archlinuxarm-keyring`, runs `pacman-key --init && --populate`, then `pacman -Su`, and restores `pacman.conf`; after a kernel upgrade the script restarts the VM once.
- **Download**: Valve's `steamdeck-images.steamos.cloud` supports Range. Single connections drop mid-way (`curl: (18) end of response with ... bytes missing`), so the downloader uses 6 connections over the remaining ranges with per-chunk resume, and finally verifies size + sha256.
- **`limactl copy`**: copying the 8.1 GB image out of the VM took ~40 s (~200 MB/s).
- **`log` is a zsh builtin**: in zsh you must write `/usr/bin/log show ...` to read the unified log.
