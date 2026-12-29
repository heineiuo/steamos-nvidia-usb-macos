#!/bin/bash
#
# steamos-nvidia-usb-macos.sh — build and flash the NVIDIA-patched SteamOS USB
# installer image on macOS (Apple Silicon).
#
#   ./steamos-nvidia-usb-macos.sh build [--force] [installer options...]
#   ./steamos-nvidia-usb-macos.sh flash --disk /dev/diskN [--yes]
#   ./steamos-nvidia-usb-macos.sh flash --volume VOLUME_NAME [--yes]
#   ./steamos-nvidia-usb-macos.sh verify --disk /dev/diskN [--image PATH]
#   ./steamos-nvidia-usb-macos.sh shell
#   ./steamos-nvidia-usb-macos.sh stop
#
# build   create/start a Lima Arch Linux ARM VM (vz + Rosetta), download the
#         official SteamOS recovery image from Valve, run
#         28allday/steamos-nvidia-installer inside the VM, and copy the
#         finished *-nvidia-usbinstall.img back to this Mac.
# flash   write that image to a USB drive, remove the Spotlight metadata macOS
#         drops into the FAT efi-A partition, verify the write and eject.
# verify  read-only comparison of a flashed USB drive against the image.
# shell   open a shell in the build VM.    stop: stop the build VM.
#
# build options: anything except --force is passed through to
# steamos-nvidia-installer.sh (e.g. --driver 580, --grow-rootfs,
# --trim-cuda, --skip-sigcheck, --hold-updates).
#
# flash options: --disk /dev/diskN (whole disk) or --volume NAME; --yes skips
# the confirmation prompt; --image PATH picks the image; --no-verify skips
# the read-back check; --no-eject keeps the drive mounted.
set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
SELF="$ROOT_DIR/$(basename -- "$0")"

# shellcheck source=lib/common.sh
. "$ROOT_DIR/lib/common.sh"
# shellcheck source=lib/download.sh
. "$ROOT_DIR/lib/download.sh"

usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; }

# ------------------------------------------------------------------ Lima VM

ensure_lima() {
  require_cmd limactl curl
  if ! instance_exists; then
    log "Creating Lima VM '$INSTANCE' (Arch Linux ARM aarch64, 4 CPU / 8 GiB / 80 GiB, vz + Rosetta)"
    mkdir -p "$CACHE_DIR/lima" "$RUN_DIR"
    if [ ! -s "$ARCH_IMAGE_FILE" ]; then
      log "Downloading Arch Linux ARM cloud image (~255 MiB)"
      download_simple "$ARCH_IMAGE_URL" "$ARCH_IMAGE_FILE"
    fi
    sed "s|__ARCH_IMAGE__|$ARCH_IMAGE_FILE|" "$ROOT_DIR/lima/archlinux-arm.yaml" > "$RUN_DIR/lima.yaml"
    limactl create --name="$INSTANCE" --tty=false --cpus=4 --memory=8 --disk=80 \
      --vm-type=vz --rosetta "$RUN_DIR/lima.yaml"
  fi
  if ! instance_running; then
    log "Starting Lima VM '$INSTANCE'"
    limactl start "$INSTANCE" --tty=false
  fi
}

provision_vm() {
  if vm_exec test -f /etc/steamos-nvidia-builder.provisioned 2>/dev/null; then
    return 0
  fi
  log "Provisioning the VM (system upgrade + build tools; a few minutes)"
  limactl copy "$ROOT_DIR/lima/provision.sh" "$INSTANCE:/tmp/provision.sh" >/dev/null
  vm_exec sudo bash /tmp/provision.sh
  log "Restarting the VM to boot the upgraded kernel"
  limactl stop "$INSTANCE"
  limactl start "$INSTANCE" --tty=false
}

# ------------------------------------------------------------------ build

print_result() {
  local f="$1" size sha
  size="$(file_size "$f")"
  sha="$(sha256_file "$f")"
  printf '\n'
  printf '  image : %s\n' "$f"
  printf '  size  : %s bytes\n' "$size"
  printf '  sha256: %s\n\n' "$sha"
  printf '  Flash it to a USB drive:\n'
  printf '    %s flash --volume <USB_VOLUME_NAME>     # or --disk /dev/diskN\n\n' "$SELF"
}

cmd_build() {
  local force=0
  local -a installer_args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=1 ;;
      -h|--help) usage; exit 0 ;;
      *) installer_args+=("$1") ;;
    esac
    shift
  done

  require_cmd limactl curl shasum
  [ "$(uname -s)" = Darwin ] || die "build must run on macOS (Lima host)"
  [ "$(uname -m)" = arm64 ] || warn "designed for Apple Silicon (arm64); continuing on $(uname -m)"

  mkdir -p "$DATA_DIR" "$RUN_DIR" "$CACHE_DIR"

  # 1) official SteamOS recovery image (Valve), verified against its sha256
  download_steamos_image

  # 2) build VM (Arch Linux ARM + Rosetta) + one-time provisioning
  ensure_lima
  provision_vm

  # 3) already built?
  local out; out="$(default_output_image)"
  if [ -s "$out" ] && [ "$force" -eq 0 ] && [ "${#installer_args[@]}" -eq 0 ]; then
    log "Finished image already exists: $out"
    log "(pass --force to rebuild it)"
    print_result "$out"
    return 0
  fi

  # 4) hand the recovery archive + helper scripts to the VM
  local vh; vh="$(vm_home)"
  [ -n "$vh" ] || die "cannot determine the home directory inside the VM"
  vm_exec mkdir -p "$vh/steamos"
  local vm_size="0"
  vm_size="$(vm_exec stat -c %s "$vh/steamos/$STEAMOS_IMAGE_NAME" 2>/dev/null || echo 0)"
  if [ "$vm_size" != "$STEAMOS_IMAGE_SIZE" ]; then
    log "Copying recovery image archive into the VM (~3.1 GiB)"
    limactl copy "$DATA_DIR/$STEAMOS_IMAGE_NAME" "$INSTANCE:$vh/steamos/$STEAMOS_IMAGE_NAME"
  fi
  limactl copy "$ROOT_DIR/lima/run-build.sh" "$INSTANCE:/tmp/run-build.sh" >/dev/null
  limactl copy "$ROOT_DIR/lima/patch-installer.py" "$INSTANCE:/tmp/patch-installer.py" >/dev/null

  # 5) build inside the VM (upstream script, x86_64 chroot via Rosetta)
  log "Running 28allday/steamos-nvidia-installer inside the VM — 10-30 min on first run"
  log "Build log: $RUN_DIR/build.log"
  local rc=0
  vm_exec bash /tmp/run-build.sh "$STEAMOS_IMAGE_NAME" ${installer_args[@]+"${installer_args[@]}"} 2>&1 \
    | tee "$RUN_DIR/build.log" || rc=$?
  [ "$rc" -eq 0 ] || die "build failed (exit $rc) — see $RUN_DIR/build.log"

  # 6) copy the finished image back to the Mac
  log "Copying finished image back to $out"
  rm -f "$out"
  limactl copy "$INSTANCE:$vh/steamos/$(output_img_name)" "$out"
  print_result "$out"
}

# ------------------------------------------------------- root / TCC handoff

# Re-run "<sub> <args...>" as root.  With a TTY we simply exec sudo.  Without
# a TTY (IDE, automation) macOS TCC ("System Policy") denies raw-disk access
# to our process tree even as root, so we generate a .command file, open it
# in Terminal.app (which the user normally has granted Full Disk Access),
# wait for it to finish, and mirror its log + exit status.
root_or_terminal() {
  local sub="$1"; shift
  if [ -t 0 ]; then
    exec sudo -- "$SELF" "$sub" "$@"
  fi
  require_cmd osascript
  mkdir -p "$RUN_DIR"
  local helper="$RUN_DIR/steamos-nvidia-usb-${sub}.command"
  local log="$RUN_DIR/${sub}-terminal.log"
  local rcfile="$RUN_DIR/${sub}-terminal.rc"
  rm -f "$log" "$rcfile"
  {
    echo '#!/bin/bash'
    printf 'cd %q\n' "$ROOT_DIR"
    printf '%q %q' "$SELF" "$sub"
    local a
    for a in "$@"; do printf ' %q' "$a"; done
    printf ' 2>&1 | tee %q\n' "$log"
    printf 'echo "${PIPESTATUS[0]}" > %q\n' "$rcfile"
    echo 'echo'
    echo 'echo "==> Done. You can close this window (it closes in 60s)."'
    echo 'sleep 60'
  } > "$helper"
  chmod +x "$helper"
  log "No TTY — opening Terminal.app for '$sub'; enter your Mac password there."
  open -a Terminal "$helper"
  local i=0
  while [ ! -f "$rcfile" ] && [ "$i" -lt 3600 ]; do sleep 1; i=$((i + 1)); done
  if [ -f "$log" ]; then cat "$log"; fi
  [ -f "$rcfile" ] || die "timed out waiting for the Terminal helper ($helper)"
  exit "$(cat "$rcfile")"
}

# ------------------------------------------------------------- flash / verify

# After a raw write macOS auto-mounts the FAT32 efi-A partition and writes
# Spotlight/fseventsd metadata into it.  Remove exactly those two directories
# and unmount again.  The touched partition number(s) are recorded in
# $RUN_DIR/cleaned_parts so verification can exclude that FAT partition.
clean_macos_metadata() {
  local disk="$1"
  rm -f "$RUN_DIR/cleaned_parts"
  local mounts part mp
  mounts="$(mount | sed -nE "s|^${disk}s([0-9]+) on (.*) \(.*|\1 \2|p")"
  [ -n "$mounts" ] || return 0
  while IFS=' ' read -r part mp; do
    [ -n "${mp:-}" ] || continue
    if [ -d "$mp/.Spotlight-V100" ] || [ -d "$mp/.fseventsd" ]; then
      log "Removing macOS Spotlight metadata from $mp (${disk}s$part)"
      rm -rf "$mp/.Spotlight-V100" "$mp/.fseventsd" 2>/dev/null || true
      printf '%s\n' "$part" >> "$RUN_DIR/cleaned_parts"
    fi
  done <<EOF
$mounts
EOF
  diskutil unmountDisk force "$disk" >/dev/null 2>&1 || true
}

flash_usage() {
  cat <<EOF
usage: $(basename "$0") flash --disk /dev/diskN [--yes] [--image PATH] [--no-verify] [--no-eject]
       $(basename "$0") flash --volume VOLUME_NAME [--yes] ...
EOF
}

cmd_flash() {
  [ "$(id -u)" -eq 0 ] || { root_or_terminal flash "$@"; return; }

  local disk="" volume="" image="" yes=0 do_verify=1 do_eject=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --disk)   disk="${2:?--disk needs /dev/diskN}"; shift ;;
      --volume) volume="${2:?--volume needs a volume name}"; shift ;;
      --image)  image="${2:?--image needs a path}"; shift ;;
      --yes|-y) yes=1 ;;
      --no-verify) do_verify=0 ;;
      --no-eject)  do_eject=0 ;;
      -h|--help) flash_usage; exit 0 ;;
      *) die "flash: unknown argument: $1" ;;
    esac
    shift
  done

  if [ -n "$volume" ]; then
    disk="$(resolve_volume "$volume")" || die "cannot resolve volume '$volume' — check 'ls /Volumes'"
  fi
  [ -n "$disk" ] || { flash_usage >&2; die "flash: --disk /dev/diskN or --volume NAME is required"; }

  require_cmd diskutil dd python3
  validate_target_disk "$disk"

  if [ -z "$image" ]; then
    image="$(default_output_image)"
    [ -f "$image" ] || die "no image at $image — run 'build' first or pass --image PATH"
  fi
  [ -f "$image" ] || die "image not found: $image"
  local img_size; img_size="$(file_size "$image")"
  [ "$img_size" -le "$TARGET_DISK_SIZE" ] || \
    die "image ($img_size bytes) is larger than $disk ($TARGET_DISK_SIZE bytes)"
  local rdisk="/dev/r${disk#/dev/}"
  local media; media="$(disk_info_field "$TARGET_DISK_INFO" 'Device / Media Name')"

  log "Target : $disk  ($TARGET_DISK_SIZE bytes, $media)"
  log "Image  : $image  ($img_size bytes)"
  log "sha256 : $(sha256_file "$image")"
  log "ALL DATA ON $disk WILL BE ERASED."

  if [ "$yes" -ne 1 ]; then
    [ -t 0 ] || die "flash: refusing to erase $disk without confirmation in a non-interactive session (pass --yes)"
    local ans=""
    printf 'Type YES to continue: '
    read -r ans
    [ "$ans" = YES ] || die "aborted"
  fi

  diskutil unmountDisk force "$disk" >/dev/null 2>&1 || true

  # Raw device access is gated by TCC: probe it before the long write.
  local probe_err=""
  probe_err="$(dd if="$rdisk" of=/dev/null bs=512 count=1 2>&1 >/dev/null || true)"
  if [ -n "$probe_err" ]; then
    case "$probe_err" in
      *"not permitted"*) tcc_error ;;
      *) die "cannot read $rdisk: $probe_err" ;;
    esac
  fi

  log "Writing $image -> $rdisk (several minutes)..."
  local t0 t1 rc=0
  t0="$(date +%s)"
  dd if="$image" of="$rdisk" bs=4m 2>"$RUN_DIR/dd.err" || rc=$?
  sync
  t1="$(date +%s)"
  cat "$RUN_DIR/dd.err" >&2 || true
  [ "$rc" -eq 0 ] || die "dd failed (exit $rc) — see $RUN_DIR/dd.err"
  log "Write finished in $((t1 - t0))s"

  # macOS may have mounted the FAT efi-A partition right after dd closed the
  # device; clean its metadata and unmount before verifying.
  sleep 1
  clean_macos_metadata "$disk"

  if [ "$do_verify" -eq 1 ]; then
    log "Verifying USB against the image (read-back)..."
    local excl=""
    [ -f "$RUN_DIR/cleaned_parts" ] && excl="$(head -1 "$RUN_DIR/cleaned_parts")"
    if [ -n "$excl" ]; then
      python3 "$ROOT_DIR/lib/verify_flash.py" "$image" "$disk" --exclude "$excl" || die "verification FAILED"
    else
      python3 "$ROOT_DIR/lib/verify_flash.py" "$image" "$disk" || die "verification FAILED"
    fi
  fi

  if [ "$do_eject" -eq 1 ]; then
    if diskutil eject "$disk" >/dev/null 2>&1; then
      log "Ejected $disk — you can unplug the USB drive."
    else
      warn "could not eject $disk"
    fi
  fi
  log "Done."
}

cmd_verify() {
  [ "$(id -u)" -eq 0 ] || { root_or_terminal verify "$@"; return; }

  local disk="" volume="" image=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --disk)   disk="${2:?--disk needs /dev/diskN}"; shift ;;
      --volume) volume="${2:?--volume needs a volume name}"; shift ;;
      --image)  image="${2:?--image needs a path}"; shift ;;
      -h|--help) echo "usage: $(basename "$0") verify --disk /dev/diskN [--image PATH]"; exit 0 ;;
      *) die "verify: unknown argument: $1" ;;
    esac
    shift
  done

  if [ -n "$volume" ]; then
    disk="$(resolve_volume "$volume")" || die "cannot resolve volume '$volume' — check 'ls /Volumes'"
  fi
  [ -n "$disk" ] || die "verify: --disk /dev/diskN or --volume NAME is required"
  require_cmd diskutil python3
  validate_target_disk "$disk"

  if [ -z "$image" ]; then
    image="$(default_output_image)"
  fi
  [ -f "$image" ] || die "image not found: $image"

  diskutil unmountDisk force "$disk" >/dev/null 2>&1 || true
  python3 "$ROOT_DIR/lib/verify_flash.py" "$image" "$disk"
}

# ------------------------------------------------------------------ misc

cmd_shell() {
  instance_exists || die "Lima VM '$INSTANCE' does not exist yet — run 'build' first"
  limactl shell "$INSTANCE"
}

cmd_stop() {
  if ! instance_exists; then
    log "No Lima VM named '$INSTANCE'"
    return 0
  fi
  limactl stop "$INSTANCE" || true
}

# ------------------------------------------------------------------ main

case "${1:-}" in
  build)  shift; cmd_build "$@" ;;
  flash)  shift; cmd_flash "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  shell)  shift; cmd_shell "$@" ;;
  stop)   shift; cmd_stop "$@" ;;
  -h|--help|help|"") usage ;;
  *) usage >&2; exit 2 ;;
esac
