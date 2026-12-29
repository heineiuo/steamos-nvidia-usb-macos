# shellcheck shell=bash
# lib/common.sh — shared configuration and helpers for steamos-nvidia-usb-macos.
# Sourced by the main script.  Everything can be overridden from the environment.
# shellcheck disable=SC2034  # most variables are used by the sourcing script

# Where downloaded / built images live on the Mac.
DATA_DIR="${STEAMOS_DATA_DIR:-$HOME/Downloads/steamos}"
RUN_DIR="$DATA_DIR/.run"        # logs, generated helper scripts, rc files
CACHE_DIR="$DATA_DIR/.cache"    # Lima cloud image

# Lima instance name.
INSTANCE="${STEAMOS_LIMA_INSTANCE:-archlinux}"

# Official SteamOS recovery image (Valve).  Override these to build another release.
STEAMOS_IMAGE_NAME="${STEAMOS_IMAGE_NAME:-steamdeck-oobe-repair-20260707.10-3.8.14.img.bz2}"
STEAMOS_IMAGE_URL="${STEAMOS_IMAGE_URL:-https://steamdeck-images.steamos.cloud/recovery/$STEAMOS_IMAGE_NAME}"
STEAMOS_IMAGE_SIZE="${STEAMOS_IMAGE_SIZE:-3357999306}"
STEAMOS_IMAGE_SHA256="${STEAMOS_IMAGE_SHA256:-4254ee02ec34ae8add9aceef1881a2ce675a9d0176171df92e0eaa1bf014c594}"

# Arch Linux ARM cloud image for the Lima VM (github.com/SuperGregM/archlinux-arm-lima).
ARCH_IMAGE_URL="${STEAMOS_ARCH_IMAGE_URL:-https://github.com/SuperGregM/archlinux-arm-lima/releases/latest/download/Arch-Linux-aarch64-cloudimg-latest.qcow2.xz}"
ARCH_IMAGE_FILE="$CACHE_DIR/lima/archlinux-arm-cloudimg.qcow2.xz"

# Upstream project that builds the NVIDIA-patched SteamOS image.
UPSTREAM_REPO="${STEAMOS_UPSTREAM_REPO:-https://github.com/28allday/steamos-nvidia-installer.git}"

# --- output helpers ---------------------------------------------------------
log()  { printf '\033[1;35m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "missing required command: $c"
  done
}

file_size() { stat -f %z "$1"; }
sha256_file() { shasum -a 256 "$1" | awk '{print $1}'; }

# --- image naming -----------------------------------------------------------
# steamdeck-oobe-repair-20260707.10-3.8.14.img.bz2
#   -> steamdeck-oobe-repair-20260707.10-3.8.14.img          (clean image, in VM)
#   -> steamdeck-oobe-repair-20260707.10-3.8.14-nvidia-usbinstall.img (result)
image_base() { local b="${STEAMOS_IMAGE_NAME%.bz2}"; echo "${b%.img}"; }
clean_img_name() { echo "$(image_base).img"; }
output_img_name() { echo "$(image_base)-nvidia-usbinstall.img"; }
default_output_image() { echo "$DATA_DIR/$(output_img_name)"; }

# --- Lima helpers -----------------------------------------------------------
instance_exists() {
  limactl list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$INSTANCE"
}

instance_running() {
  limactl list 2>/dev/null | awk -v n="$INSTANCE" 'NR>1 && $1==n {print $2}' | grep -q '^Running'
}

vm_exec() { limactl shell "$INSTANCE" "$@"; }

vm_home() {
  local h
  h="$(limactl shell "$INSTANCE" bash -lc 'echo "$HOME"')"
  printf '%s' "${h//$'\r'/}"
}

# --- macOS disk helpers -----------------------------------------------------
disk_info_field() {  # disk_info_field "<diskutil info output>" "<field name>"
  printf '%s\n' "$1" | awk -F': *' -v k="$2" '$1 ~ ("^ *" k "$") {print $2; exit}'
}

resolve_volume() {  # /Volumes/<name> -> /dev/diskN (whole disk)
  local name="$1" info whole
  info="$(diskutil info "/Volumes/$name" 2>/dev/null)" || return 1
  whole="$(printf '%s\n' "$info" | awk -F': *' '$1 ~ /^ *Part of Whole$/ {gsub(/ /,"",$2); print $2; exit}')"
  [ -n "$whole" ] || return 1
  printf '/dev/%s\n' "$whole"
}

# Sets TARGET_DISK_INFO and TARGET_DISK_SIZE.  Refuses anything that is not a
# writable external whole disk (so an internal Mac disk can never be targeted).
validate_target_disk() {
  local disk="$1"
  case "$disk" in
    /dev/disk[0-9]|/dev/disk[0-9][0-9]|/dev/disk[0-9][0-9][0-9]) ;;
    *) die "target must be a whole disk like /dev/disk4 (got: '$disk')" ;;
  esac
  TARGET_DISK_INFO="$(diskutil info "$disk" 2>/dev/null)" || die "diskutil cannot find $disk"
  local whole loc ro
  whole="$(disk_info_field "$TARGET_DISK_INFO" Whole)"
  loc="$(disk_info_field "$TARGET_DISK_INFO" 'Device Location')"
  ro="$(disk_info_field "$TARGET_DISK_INFO" 'Media Read-Only')"
  [ "$whole" = Yes ] || die "refusing: $disk is not a whole disk"
  [ "$loc" = External ] || die "refusing: $disk is not an external disk (Device Location: ${loc:-unknown})"
  [ "$ro" = No ] || die "refusing: $disk is read-only"
  TARGET_DISK_SIZE="$(printf '%s\n' "$TARGET_DISK_INFO" | sed -nE 's/^ *Disk Size:.*\(([0-9]+) Bytes\).*/\1/p' | head -1)"
  [ -n "$TARGET_DISK_SIZE" ] || die "cannot determine the size of $disk"
}

tcc_error() {
  cat >&2 <<'EOF'
[fail] macOS denied raw disk access ("Operation not permitted" — System Policy / TCC).

       The process tree that opens /dev/rdiskX needs Full Disk Access:
         System Settings -> Privacy & Security -> Full Disk Access
       Enable it for Terminal.app (or for the terminal/IDE you are running this
       from), then retry.  When this script is launched without a TTY it
       automatically hands the root part over to Terminal.app, which usually
       already has that permission.
EOF
  exit 3
}
