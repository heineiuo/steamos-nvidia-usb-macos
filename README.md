# steamos-nvidia-usb-macos

**English** | [简体中文](README_zh.md)

Build the NVIDIA-patched SteamOS USB installer image from [28allday/steamos-nvidia-installer](https://github.com/28allday/steamos-nvidia-installer) on an Apple Silicon Mac with one command — and flash it safely to a USB drive.

It does all of this automatically:

1. Creates/starts an **Arch Linux ARM VM** with [Lima](https://lima-vm.io/) (`vz` + Rosetta, 4 CPU / 8 GiB / 80 GiB, aarch64).
2. **Downloads Valve's official SteamOS recovery image** (multi-connection ranged download, resumable, sha256-verified).
3. Inside the VM: decompresses the image, clones the upstream project, applies an **arm64/Rosetta compatibility patch** (mounts `/proc` inside the chroot), and runs `steamos-nvidia-installer.sh`.
4. Copies the finished `*-nvidia-usbinstall.img` back to the Mac.
5. `flash` subcommand: verifies the target is a writable **external whole disk** → asks for confirmation → `dd` → removes the Spotlight metadata macOS drops into the `efi-A` partition → **reads the image back and verifies it byte-for-byte** → ejects the drive.

See [docs/NOTES.md](docs/NOTES.md) for the macOS-specific findings (Rosetta chroot, TCC / Full Disk Access, Spotlight metadata in the FAT `efi-A` partition).

## Why this exists

`steamos-nvidia-installer` needs Linux + root: it loop-mounts the SteamOS image and compiles NVIDIA kernel modules in an x86_64 chroot. On an Apple Silicon Mac there are three obstacles, and this project handles all of them:

| Problem | Solution |
|---|---|
| There is no Linux on the Mac | An Arch Linux ARM VM via Lima |
| The SteamOS toolchain is x86_64 | Rosetta's binfmt_misc transparently runs the `.ko` build, `pacman`, `depmod`, ... |
| Rosetta needs `/proc` inside the chroot, which upstream does not mount for the image rootfs | `lima/patch-installer.py` adds it (idempotent; a no-op on x86_64 hosts) |
| macOS TCC blocks writing `/dev/rdisk*` (`Operation not permitted`, even as root) | Without a TTY the privileged part is handed to Terminal.app (which usually has Full Disk Access) |
| After writing, macOS auto-mounts the FAT `efi-A` partition and writes `.Spotlight-V100` / `.fseventsd` | Those two directories are removed; verification compares "all bytes outside that FAT partition" |

## Requirements

- macOS 13+, Apple Silicon (M series)
- [Lima](https://lima-vm.io/): `brew install lima` (tested with 1.2.1)
- `curl`, `python3`, `shasum` (included with macOS; `python3` needs the Xcode Command Line Tools: `xcode-select --install`)
- Disk space: ~30 GB for the first run (~12 GB on the host + a ~25 GB sparse VM disk)
- Target PC: NVIDIA **RTX 20 series (Turing) or newer**, UEFI boot, **Secure Boot disabled**, USB drive ≥ 16 GB

## Quick start

```bash
git clone https://github.com/heineiuo/steamos-nvidia-usb-macos.git
cd steamos-nvidia-usb-macos

# 1) Build. First run: downloads the Arch ARM cloud image (~255 MiB) and the
#    SteamOS image (3.1 GiB), then compiles the NVIDIA kernel module under
#    Rosetta — roughly 20–30 minutes on an M1. Later runs reuse the cache
#    and take ~2–5 minutes.
./steamos-nvidia-usb-macos.sh build

# Output: ~/Downloads/steamos/steamdeck-oobe-repair-20260707.10-3.8.14-nvidia-usbinstall.img

# 2) Plug in the USB drive and check its volume name (or find the /dev/diskN
#    with `diskutil list external physical`)
ls /Volumes

# 3) Flash (asks you to type YES; when run in a terminal, sudo asks for your Mac password)
./steamos-nvidia-usb-macos.sh flash --volume YOUR_USB_NAME
# or pass the whole-disk device explicitly:
./steamos-nvidia-usb-macos.sh flash --disk /dev/disk4
```

After writing, `flash` reads back from the USB drive, compares it with the image, prints `OK: ...` and ejects the drive. You can now unplug it and boot the target PC from it.

### Running from an IDE / automation agent

When `flash` / `verify` is launched without a TTY (e.g. from an IDE or an agent), the script writes a `.command` file and opens it with `open -a Terminal`: **enter your Mac password once in the Terminal window**, and the script waits for it to finish, then mirrors its log and exit code back to the current terminal. This is needed because macOS TCC attributes raw-disk access of `dd` to the "responsible process", and Terminal.app usually has Full Disk Access.

## Commands

| Command | Description |
|---|---|
| `build [--force] [upstream installer options...]` | Build the image. Every option except `--force` is passed through to `steamos-nvidia-installer.sh`, e.g. `--driver 580`, `--grow-rootfs`, `--trim-cuda`, `--skip-sigcheck`, `--hold-updates`. `--force` rebuilds an already existing output image |
| `flash --disk /dev/diskN \| --volume NAME [--yes] [--image PATH] [--no-verify] [--no-eject]` | Flash + clean metadata + read-back verify + eject. `--yes` skips the prompt (required when non-interactive) |
| `verify --disk /dev/diskN [--image PATH]` | Read-only comparison of a flashed USB drive against the image (needs root / Full Disk Access; also goes through sudo or Terminal automatically) |
| `shell` | Open a shell in the build VM |
| `stop` | Stop the VM (`limactl delete archlinux` removes it completely; `rm -rf ~/Downloads/steamos/.cache` clears the cache) |

Environment variables (all optional):

| Variable | Default |
|---|---|
| `STEAMOS_DATA_DIR` | `~/Downloads/steamos` (images, logs, `.run/`, `.cache/`) |
| `STEAMOS_LIMA_INSTANCE` | `archlinux` |
| `STEAMOS_IMAGE_NAME` / `STEAMOS_IMAGE_URL` / `STEAMOS_IMAGE_SIZE` / `STEAMOS_IMAGE_SHA256` | the pinned official 3.8.14 recovery image (see `lib/common.sh`) |
| `STEAMOS_ARCH_IMAGE_URL` | latest SuperGregM/archlinux-arm-lima aarch64 cloud image |

To use another SteamOS release: pick the new `steamdeck-oobe-repair-*.img.bz2` from <https://steamdeck-images.steamos.cloud/recovery/>, set the four variables above (size from the file size, sha256 from `shasum -a 256`).

## Build output (as tested)

- SteamOS recovery image: `steamdeck-oobe-repair-20260707.10-3.8.14.img.bz2`
  - 3,357,999,306 bytes, sha256 `4254ee02ec34ae8add9aceef1881a2ce675a9d0176171df92e0eaa1bf014c594`
  - 8,120,172,544 bytes after decompression
- NVIDIA driver: `nvidia-open (DKMS) 620.85.02-1` (Arch's version resolved by the default `--driver latest`), built for the SteamOS kernel `6.16.12-valve24.4-1-neptune-616-gfe145653a794`
- Finished image: `steamdeck-oobe-repair-20260707.10-3.8.14-nvidia-usbinstall.img`, 8,120,172,544 bytes (see the `build` output for its sha256)
- Update policy: self-healing by default (an OS update from inside Steam automatically rebuilds the driver for the new slot)
- Free space in rootfs after installing the driver: ~210 MB (the upstream script's check passes; if it ever gets tight, rebuild with `build --force --grow-rootfs` or `--trim-cuda`)

Tested on: macOS 27.3.1, Apple M1 / 16 GB, Lima 1.2.1 (`vz`), Arch Linux ARM kernel `7.4.0-4-aarch64-ARCH`.

## `flash` safety checks

- Only accepts a **whole disk** `/dev/diskN` (partitions such as `disk4s1` are rejected) or a `/Volumes/<NAME>` that resolves to a whole disk
- `diskutil info` must report `Whole: Yes`, `Device Location: External`, `Media Read-Only: No` — internal disks are always refused
- The image must not be larger than the USB drive
- Prints target disk, size, model, image path and sha256, and requires typing `YES` (non-interactive runs must pass `--yes`)
- Raw-disk access (TCC) is probed before writing: if it is denied you get an explanation and instructions instead of a half-finished write

## Known limitations

- Only verified on **Apple Silicon** + macOS 27.3.1 + Lima 1.2.1.
- If upstream `steamos-nvidia-installer.sh` changes, the anchors in `lima/patch-installer.py` may stop matching: the script then **fails loudly** and asks you to update the patch; it never silently produces a broken image.
- The DKMS build under Rosetta takes ~15 minutes (native x86_64: ~10–20 minutes); the whole first build takes ~20–30 minutes. That is expected.
- If Terminal.app (or your terminal) does not have Full Disk Access on your Mac, the first `flash` tells you to enable it in System Settings → Privacy & Security → Full Disk Access.

## Repository layout

```
steamos-nvidia-usb-macos.sh   entry point: build / flash / verify / shell / stop
lib/common.sh                 config (image version/sha256/paths), checks, disk checks, TCC hints
lib/download.sh               multi-connection resumable download + sha256 verification
lib/verify_flash.py           read-back verification (whole-image hash / excluding the FAT partition macOS touched)
lima/archlinux-arm.yaml       Lima template (Arch Linux ARM + vz + Rosetta)
lima/provision.sh             one-time VM provisioning (system upgrade + build dependencies)
lima/run-build.sh             inside the VM: decompress, clone upstream, patch, run the installer
lima/patch-installer.py       arm64/Rosetta chroot patch for the upstream script
docs/NOTES.md                 notes on the pitfalls (Rosetta, TCC, Spotlight, GPT verification, ...)
```

## Disclaimer

This project only wires together Valve's official image download URL and the upstream open-source script; it does **not** redistribute any Valve or NVIDIA content. Not affiliated with Valve, NVIDIA, or 28allday. MIT License.
