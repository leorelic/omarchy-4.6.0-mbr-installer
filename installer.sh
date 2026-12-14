#!/usr/bin/env bash
#
# Omarchy 4.6.0 — Legacy BIOS/MBR installer
#
# Full-screen Omarchy 4.6.0 Legacy BIOS/MBR installer.
# Reuses the release's protected-install orchestrator and root image.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ISO="$SCRIPT_DIR/omarchy-4.6.0-x86.iso"
INSTALLER_LOG="$SCRIPT_DIR/installer.log"
OMARCHY_INSTALLER_LOG="$SCRIPT_DIR/installer-om.log"
APP_NAME="OMARCHY 4.6.0  /  MBR INSTALLER"
INSTALL_WORK_DIR="/run/omarchy-mbr-installer"

# Keep a complete transcript beside installer.sh and the ISO, while still
# sending the interface to the original terminal output.
if ! : >>"$INSTALLER_LOG" 2>/dev/null; then
  printf 'ERROR: Cannot write installer log beside the installer: %s\n' "$INSTALLER_LOG" >&2
  exit 1
fi
if ! : >"$OMARCHY_INSTALLER_LOG" 2>/dev/null; then
  printf 'ERROR: Cannot create the official Omarchy output log beside the installer: %s\n' "$OMARCHY_INSTALLER_LOG" >&2
  exit 1
fi
printf '===== Official Omarchy 4.6.0 installer output: %s =====\n' "$(date --iso-8601=seconds 2>/dev/null || date)" >>"$OMARCHY_INSTALLER_LOG"
exec 3>&1
exec > >(tee -a "$INSTALLER_LOG" >&3) 2>&1
printf '\n===== Omarchy 4.6.0 installer started: %s =====\n' "$(date --iso-8601=seconds 2>/dev/null || date)"

die() {
  local rc=$? message="$1"
  if [[ ${2:-} =~ ^[0-9]+$ ]]; then rc=$2; fi
  printf 'ERROR: %s\n' "$message" >&2
  FAILURE_REASON="$message"
  FAILURE_EXIT_CODE=$rc
  FAILURE_STAGE="${STATUS_MESSAGE:-Preflight}"
  FAILURE_LOG_TAIL="$(sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g' "$INSTALLER_LOG" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 5 || true)"
  if [[ ${TTY_OK:-false} == true ]] && declare -F render >/dev/null 2>&1; then
    PAGE=error
    STATUS_MESSAGE="Stopped: $message"
    render
    printf '\n\033[?25h'
    read -r -p "Press Enter to return to the shell... " _ </dev/tty
  fi
  exit 1
}

[[ $EUID -eq 0 ]] || die "Run from the Arch live environment as root."
[[ -f "$ISO" ]] || die "ISO not found beside installer.sh: $ISO"
for cmd in lsblk findmnt mountpoint sfdisk blkid timedatectl awk sed mount umount mkdir tee tail grep head find losetup python3 sha256sum; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command missing: $cmd"
done

TTY_OK=false
[[ -t 3 && -t 0 ]] && TTY_OK=true
ALT_SCREEN=false
ISO_MOUNT_OWNED=false
ISO_BIND_OWNED=false
LIVE_ROOT_OWNED=false
LIVE_LOG_BIND_OWNED=false
LIVE_TARGET_BIND_OWNED=false
OFFLINE_MIRROR_BIND_OWNED=false
BTRFS_TOP_OWNED=false
OMARCHY_ISO_PATH_BIND_OWNED=false
OMARCHY_PATH_BIND_OWNED=false
OMARCHY_ISO_PATH_DIR_CREATED=false
OMARCHY_PATH_DIR_CREATED=false
if $TTY_OK; then
  printf '\033[?1049h\033[?25l'
  ALT_SCREEN=true
fi

has_mounts_at_or_below() {
  local root=$1
  findmnt -rn -o TARGET | awk -v root="$root" '
    $0 == root || index($0, root "/") == 1 { found=1 }
    END { exit !found }
  '
}

cleanup() {
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH
  for secret_file in "${INSTALL_CONFIG:-}" "${INSTALL_CREDS:-}" "${INSTALL_RUNNER:-}"; do
    if [[ -n $secret_file ]]; then rm -f -- "$secret_file"; fi
  done
  if $TTY_OK; then stty echo </dev/tty 2>/dev/null || true; fi

  # Unmount only mounts created by this invocation, in reverse mount order.
  if [[ ${LIVE_LOG_BIND_OWNED:-false} == true ]]; then
    if umount "$LIVE_ROOT/var/log" >/dev/null 2>&1; then LIVE_LOG_BIND_OWNED=false
    else printf 'WARNING: could not unmount %s; leaving its mount tree untouched.\n' "$LIVE_ROOT/var/log" >&2; fi
  fi
  if [[ ${LIVE_TARGET_BIND_OWNED:-false} == true ]]; then
    if umount -R "$LIVE_ROOT/mnt" >/dev/null 2>&1; then LIVE_TARGET_BIND_OWNED=false
    else printf 'WARNING: could not unmount %s; leaving its mount tree untouched.\n' "$LIVE_ROOT/mnt" >&2; fi
  fi

  # The official Python orchestrator uses the fixed host path below.
  if [[ ${OFFLINE_MIRROR_BIND_OWNED:-false} == true ]]; then
    if umount /var/cache/omarchy/mirror/offline >/dev/null 2>&1; then OFFLINE_MIRROR_BIND_OWNED=false
    else printf 'WARNING: could not unmount /var/cache/omarchy/mirror/offline.\\n' >&2; fi
  fi

  # Remove only the runtime paths this invocation bind-mounted.
  if [[ ${OMARCHY_PATH_BIND_OWNED:-false} == true ]]; then
    if umount /usr/share/omarchy >/dev/null 2>&1; then OMARCHY_PATH_BIND_OWNED=false
    else printf 'WARNING: could not unmount /usr/share/omarchy.\n' >&2; fi
  fi
  if [[ ${OMARCHY_ISO_PATH_BIND_OWNED:-false} == true ]]; then
    if umount /usr/share/omarchy-iso >/dev/null 2>&1; then OMARCHY_ISO_PATH_BIND_OWNED=false
    else printf 'WARNING: could not unmount /usr/share/omarchy-iso.\n' >&2; fi
  fi
  if [[ ${OMARCHY_PATH_DIR_CREATED:-false} == true && ${OMARCHY_PATH_BIND_OWNED:-false} == false ]]; then
    rmdir /usr/share/omarchy 2>/dev/null || true
  fi
  if [[ ${OMARCHY_ISO_PATH_DIR_CREATED:-false} == true && ${OMARCHY_ISO_PATH_BIND_OWNED:-false} == false ]]; then
    rmdir /usr/share/omarchy-iso 2>/dev/null || true
  fi
  if [[ ${BTRFS_TOP_OWNED:-false} == true ]]; then
    if umount "$INSTALL_WORK_DIR/btrfs-top" >/dev/null 2>&1; then BTRFS_TOP_OWNED=false
    else printf 'WARNING: could not unmount %s.\n' "$INSTALL_WORK_DIR/btrfs-top" >&2; fi
  fi

  if [[ ${INSTALL_SUCCESS:-false} != true ]]; then
    if [[ ${TARGET_MOUNT_OWNED:-false} == true ]]; then
      if umount -R "${TARGET_MOUNT:-/mnt}" >/dev/null 2>&1; then TARGET_MOUNT_OWNED=false
      else printf 'WARNING: could not unmount target %s.\n' "${TARGET_MOUNT:-/mnt}" >&2; fi
    fi
    if [[ ${ROOT_MAPPER_OWNED:-false} == true && -e ${ROOT_MAPPER:-/dev/mapper/omarchy_root} ]]; then
      if cryptsetup close omarchy_root >/dev/null 2>&1; then ROOT_MAPPER_OWNED=false
      else printf 'WARNING: could not close /dev/mapper/omarchy_root.\n' >&2; fi
    fi
  fi

  if [[ ${ISO_BIND_OWNED:-false} == true ]]; then
    if umount "$INSTALL_WORK_DIR/iso" >/dev/null 2>&1; then ISO_BIND_OWNED=false
    else printf 'WARNING: could not unmount ISO bind mount %s.\n' "$INSTALL_WORK_DIR/iso" >&2; fi
  fi
  if [[ ${LIVE_ROOT_OWNED:-false} == true ]]; then
    if umount "$LIVE_ROOT" >/dev/null 2>&1; then LIVE_ROOT_OWNED=false
    else printf 'WARNING: could not unmount live SquashFS %s.\n' "$LIVE_ROOT" >&2; fi
  fi
  if [[ ${ISO_MOUNT_OWNED:-false} == true ]]; then
    if umount "$ISO_MOUNT" >/dev/null 2>&1; then ISO_MOUNT_OWNED=false
    else printf 'WARNING: could not unmount ISO %s. It has not been deleted.\n' "$ISO_MOUNT" >&2; fi
  fi

  # Never recursively delete a directory that contains a mount. Only remove
  # known empty mountpoint directories after every owned mount is gone.
  if [[ -n ${INSTALL_WORK_DIR:-} ]] && ! has_mounts_at_or_below "$INSTALL_WORK_DIR"; then
    rmdir "$INSTALL_WORK_DIR/iso" "$INSTALL_WORK_DIR/btrfs-top" "$INSTALL_WORK_DIR/target" "$INSTALL_WORK_DIR" 2>/dev/null || true
  elif [[ -n ${INSTALL_WORK_DIR:-} ]]; then
    printf 'WARNING: mounts remain under %s; preserving that directory.\n' "$INSTALL_WORK_DIR" >&2
  fi
  if [[ -n ${RUNTIME_TMP:-} ]] && ! has_mounts_at_or_below "$RUNTIME_TMP"; then
    rmdir "$ISO_MOUNT" "$LIVE_ROOT" "$RUNTIME_TMP" 2>/dev/null || true
  elif [[ -n ${RUNTIME_TMP:-} ]]; then
    printf 'WARNING: mounts remain under %s; preserving that directory.\n' "$RUNTIME_TMP" >&2
  fi
  if $ALT_SCREEN; then
    printf '\033[0m\033[?25h\033[?1049l'
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

TERM_COLS=80
TERM_ROWS=24
if $TTY_OK; then
  # stty prints "rows columns"; IFS is intentionally restricted globally,
  # so set it locally here to ensure both values are read correctly.
  IFS=' ' read -r TERM_ROWS TERM_COLS < <(stty size </dev/tty 2>/dev/null || printf '24 80\n')
fi
[[ "$TERM_COLS" =~ ^[0-9]+$ ]] || TERM_COLS=80
[[ "$TERM_ROWS" =~ ^[0-9]+$ ]] || TERM_ROWS=24
# Fit the frame to the real terminal width, keeping it horizontally centered.
BOX_W=$((TERM_COLS - 2))
(( BOX_W > 96 )) && BOX_W=96
(( BOX_W < 50 )) && BOX_W=$((TERM_COLS > 4 ? TERM_COLS - 2 : TERM_COLS))
INNER_W=$((BOX_W - 4))

BOOT_MODE="Legacy BIOS"
[[ -d /sys/firmware/efi ]] && BOOT_MODE="UEFI"
DISK_ROWS="$(lsblk --ascii -e7 -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS 2>/dev/null | head -8 || true)"
[[ -n $DISK_ROWS ]] || DISK_ROWS="(unable to read block devices)"

STAGES=("Startup checks" "ISO presence" "Boot mode" "Block-device inventory" "Partition-target installer")
STAGE_STATE=("WAIT" "WAIT" "WAIT" "WAIT" "WAIT")
STAGE_NOTE=("Not started" "Not started" "Not started" "Not started" "Not started")

# ANSI palette
RED=$'\033[31m'
GREEN=$'\033[32m'
WHITE=$'\033[37m'
RESET=$'\033[0m'
YELLOW_BG=$'\033[103m'
DARK_BG=$'\033[100m'
INSTALL_PROGRESS=0

repeat_char() {
  local char=$1 count=$2
  printf -v REPEAT '%*s' "$count" ''
  REPEAT=${REPEAT// /$char}
  printf '%s' "$REPEAT"
}

# Content width is BOX_W - 4: borders plus one padding space on each side.
# fold wraps long paths and status messages instead of letting them break the frame.
frame_line() {
  local color=$1 value=$2 part wrap_mode=${3:-words}
  while IFS= read -r part; do
    printf '%s%s│%s %s%-*s%s %s│%s\n' \
      "$pad" "$RED" "$RESET" "$color" "$INNER_W" "$part" "$RESET" "$RED" "$RESET"
  done < <(
    if [[ $wrap_mode == hard ]]; then
      printf '%s\n' "$value" | expand -t 8 | fold -w "$INNER_W"
    else
      printf '%s\n' "$value" | fold -s -w "$INNER_W"
    fi
  )
}

frame_rule() {
  printf '%s%s├%s┤%s\n' "$pad" "$RED" "$(repeat_char '─' "$((BOX_W - 2))")" "$RESET"
}

draw_progress_bar() {
  local width=$((INNER_W - 2)) filled
  (( width < 8 )) && width=8
  filled=$((width * INSTALL_PROGRESS / 100))
  (( filled > width )) && filled=$width
  printf '%s%s│%s ' "$pad" "$RED" "$RESET"
  printf '%s' "$YELLOW_BG"
  repeat_char ' ' "$filled"
  printf '%s%s' "$RESET" "$DARK_BG"
  repeat_char ' ' "$((width - filled))"
  printf '%s │%s\n' "$RESET" "$RED"
  printf '%s' "$RESET"
}

set_install_progress() {
  INSTALL_PROGRESS=$1
  STATUS_MESSAGE=$2
  PAGE=progress
  render
}

# Mount the ISO and its live SquashFS in place. Nothing is extracted to disk.
RUNTIME_TMP="/tmp/omarchy-mbr-installer"
ISO_MOUNT="$RUNTIME_TMP/iso"
LIVE_ROOT="$RUNTIME_TMP/live-root"
AIROOTFS=""
for stale_mount in "$ISO_MOUNT" "$LIVE_ROOT" "$INSTALL_WORK_DIR/iso" "$INSTALL_WORK_DIR/host-bash"; do
  findmnt -rn -M "$stale_mount" >/dev/null 2>&1 &&
    die "A mount from an earlier installer run is still present at $stale_mount. It was not touched; inspect it before retrying."
done
mkdir -p "$RUNTIME_TMP" "$ISO_MOUNT" "$LIVE_ROOT" "$INSTALL_WORK_DIR/iso" ||
  die "Could not create temporary ISO mountpoints."
mount -o loop,ro "$ISO" "$ISO_MOUNT" || die "Could not mount the Omarchy 4.6.0 ISO."
ISO_MOUNT_OWNED=true
mount --bind "$ISO_MOUNT" "$INSTALL_WORK_DIR/iso" ||
  die "Could not expose the mounted ISO through the live runtime's /run."
ISO_BIND_OWNED=true
AIROOTFS="$ISO_MOUNT/arch/x86_64/airootfs.sfs"
[[ -s $AIROOTFS ]] || die "Omarchy live filesystem not found at arch/x86_64/airootfs.sfs."
mount -t squashfs -o loop,ro "$AIROOTFS" "$LIVE_ROOT" || die "Could not mount Omarchy's live SquashFS."
LIVE_ROOT_OWNED=true
mkdir -p "$LIVE_ROOT/mnt" "$LIVE_ROOT/var/log" ||
  die "Could not prepare bind-mount locations for the Omarchy runtime."

# Load the exact keyboard labels, console maps and input-method metadata from the mounted 4.6.0 runtime.
OMARCHY_PATH="$LIVE_ROOT/usr/share/omarchy"
# Omarchy 4.6.0's own configurator first checks the ISO-vendored copy,
# then falls back to the runtime package's provisioning path.
SETUP_FORM="$LIVE_ROOT/usr/share/omarchy-iso/setup-form.sh"
if [[ ! -r "$SETUP_FORM" ]]; then
  SETUP_FORM="$LIVE_ROOT/usr/share/omarchy/install/provisioning/setup-form.sh"
fi
if [[ -r "$SETUP_FORM" ]]; then
  # shellcheck disable=SC1091
  source "$SETUP_FORM"
else
  die "Omarchy 4.6.0 setup form is missing from both the ISO-vendored and runtime-package locations."
fi
KEYBOARD_LABELS=()
KEYBOARD_MAPS=()
KEYBOARD_INPUT_METHODS=()
KEYBOARD_XKB_LAYOUTS=()
if [[ -n ${OMARCHY_KEYBOARD_LAYOUTS:-} ]]; then
  while IFS='|' read -r label keymap input_method xkb_layout; do
    [[ -n $label && -n $keymap ]] || continue
    KEYBOARD_LABELS+=("$label")
    KEYBOARD_MAPS+=("$keymap")
    KEYBOARD_INPUT_METHODS+=("${input_method:-none}")
    KEYBOARD_XKB_LAYOUTS+=("$xkb_layout")
  done <<<"$OMARCHY_KEYBOARD_LAYOUTS"
fi
ALL_TIMEZONES=()
TIMEZONE_MATCHES=()
TIMEZONE_FILTER=""
KEYBOARD_MATCH_LABELS=()
KEYBOARD_MATCH_MAPS=()
KEYBOARD_MATCH_INPUT_METHODS=()
KEYBOARD_MATCH_XKB_LAYOUTS=()
KEYBOARD_FILTER=""
KEYBOARD_INPUT_METHOD="none"
KEYBOARD_XKB_LAYOUT=""

filter_timezones() {
  local zone
  TIMEZONE_MATCHES=()
  for zone in "${ALL_TIMEZONES[@]}"; do
    if [[ -z $TIMEZONE_FILTER || ${zone,,} == *${TIMEZONE_FILTER,,}* ]]; then
      TIMEZONE_MATCHES+=("$zone")
    fi
  done
  (("${#TIMEZONE_MATCHES[@]}" > 0)) || TIMEZONE_MATCHES=()
}

filter_keyboards() {
  local i label
  KEYBOARD_MATCH_LABELS=()
  KEYBOARD_MATCH_MAPS=()
  KEYBOARD_MATCH_INPUT_METHODS=()
  KEYBOARD_MATCH_XKB_LAYOUTS=()
  for i in "${!KEYBOARD_LABELS[@]}"; do
    label=${KEYBOARD_LABELS[i]}
    if [[ -z $KEYBOARD_FILTER || ${label,,} == *${KEYBOARD_FILTER,,}* ]]; then
      KEYBOARD_MATCH_LABELS+=("$label")
      KEYBOARD_MATCH_MAPS+=("${KEYBOARD_MAPS[i]}")
      KEYBOARD_MATCH_INPUT_METHODS+=("${KEYBOARD_INPUT_METHODS[i]}")
      KEYBOARD_MATCH_XKB_LAYOUTS+=("${KEYBOARD_XKB_LAYOUTS[i]}")
    fi
  done
}

# Read a secret without echoing it; display only one asterisk per character.
read_secret_stars() {
  local destination=$1 char
  local value=""
  while IFS= read -r -s -n1 char </dev/tty; do
    [[ -z $char ]] && break
    case "$char" in
      $'\177'|$'\b')
        if (("${#value}" > 0)); then
          value=${value%?}
          printf '\b \b' >/dev/tty
        fi
        ;;
      *)
        value+=$char
        printf '*' >/dev/tty
        ;;
    esac
  done
  printf -v "$destination" '%s' "$value"
  printf '\n' >/dev/tty
}

# Omarchy 4.6.0 hostname convention: username + normalized DMI maker/model.
generate_omarchy_hostname() {
  local user=${1:0:30} vendor="" model="" maker="" first=""
  local IFS=' '
  if declare -F omarchy_generate_hostname >/dev/null 2>&1; then
    username=$user
    omarchy_generate_hostname
    printf '%s\n' "$hostname"
    return 0
  fi
  local -a words=()
  if [[ -r /sys/class/dmi/id/sys_vendor ]]; then
    vendor=$(</sys/class/dmi/id/sys_vendor)
    if [[ ${vendor,,} == lenovo ]]; then
      model=$(cat /sys/class/dmi/id/product_version 2>/dev/null || true)
    else
      model=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
    fi
  fi
  case "${vendor,,} ${model,,}" in
    *qemu*|*virtualbox*|*vmware*|*"virtual machine"*|*kvm*|*parallels*|*bochs*|*"xen "*)
      maker=vm; model=""
      ;;
    *)
      case "${vendor,,}" in *"to be filled"*|*"system manufacturer"*|*"default string"*|*"not applicable"*) vendor="" ;; esac
      case "${model,,}" in *"to be filled"*|*"system product name"*|*"default string"*|*"not applicable"*) model="" ;; esac
      first=$(printf '%s' "${vendor%% *}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
      case "$first" in asustek) maker=asus ;; micro-star) maker=msi ;; hewlett-packard) maker=hp ;; *) maker=$first ;; esac
      model=$(sed -E 's/\([^)]*\)//g' <<<"$model" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/ /g')
      read -r -a words <<<"$model"
      if [[ ${words[0]:-} == "$maker" || ${words[0]:-} == "$first" ]]; then words=("${words[@]:1}"); fi
      model="${words[0]:-}${words[1]:-}"
      maker=${maker:0:12}; model=${model:0:16}
      ;;
  esac
  [[ -n $maker$model ]] || maker=omarchy
  printf '%s %s%s\n' "$user" "$maker" "$model" |
    tr '[:upper:]' '[:lower:]' |
    sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' |
    cut -c1-63
}

# All temporary credentials/configuration live on the live system's /run tmpfs.
INSTALL_WORK_DIR="/run/omarchy-mbr-installer"
BACKUP_DIR="/var/log/omarchy-mbr-installer"
INSTALL_SUCCESS=false
TARGET_MOUNT_OWNED=false
ROOT_MAPPER_OWNED=false
INSTALL_CONFIG="$INSTALL_WORK_DIR/user_configuration.json"
INSTALL_CREDS="$INSTALL_WORK_DIR/user_credentials.json"
INSTALL_RUNNER="$INSTALL_WORK_DIR/run_official_installer.py"
INSTALL_LOG="/var/log/omarchy-install.log"
INSTALL_STATE="/run/omarchy-install/state.json"
# Keep the host live-session /mnt (including USB2) completely untouched.
# The prepared target is bind-mounted as /mnt only inside the Omarchy chroot.
TARGET_MOUNT="$INSTALL_WORK_DIR/target"
ROOT_MAPPER="/dev/mapper/omarchy_root"
BOOT_SIZE_BYTES=$((2 * 1024 * 1024 * 1024))
BOOT_SIZE_LABEL="2 GiB"
ROOT_SIZE_LABEL="unknown"
BOOT_PARTITION=""
BOOT_PART_NUM=""
ROOT_END=""
BOOT_START=""
BOOT_END=""
TARGET_START=""
TARGET_END=""
TARGET_PART_NUM=""
TARGET_SECTOR_SIZE=""
BOOT_PART_KIND=""
MBR_BACKUP_SECTORS=1
SCRIPT_SOURCE_DISK=""
LIVE_SOURCE_DISK=""
PASSWORD_HASH=""

disk_for_source() {
  local source=$1 type parent backing
  source=${source%%\[*}
  [[ -b $source ]] || return 1
  type=$(lsblk -dnro TYPE "$source" 2>/dev/null | head -n1)
  case "$type" in
    disk) printf '%s\n' "$source"; return 0 ;;
    part)
      parent=$(lsblk -dnro PKNAME "$source" 2>/dev/null | head -n1)
      [[ -n $parent ]] && printf '/dev/%s\n' "$parent"
      return 0
      ;;
    loop)
      backing=$(losetup -n -O BACK-FILE "$source" 2>/dev/null | head -n1)
      [[ -n $backing ]] || return 1
      source=$(findmnt -no SOURCE -T "$backing" 2>/dev/null | head -n1)
      [[ -b $source ]] || return 1
      type=$(lsblk -dnro TYPE "$source" 2>/dev/null | head -n1)
      if [[ $type == part ]]; then
        parent=$(lsblk -dnro PKNAME "$source" 2>/dev/null | head -n1)
        [[ -n $parent ]] && printf '/dev/%s\n' "$parent"
      elif [[ $type == disk ]]; then
        printf '%s\n' "$source"
      else
        return 1
      fi
      return 0
      ;;
  esac
  return 1
}

check_official_runtime() {
  local version runtime_package="omarchy"
  for cmd in lsblk findmnt sfdisk blkid timedatectl awk sed grep head wc find dd \
    parted partprobe blockdev wipefs mkfs.fat mkfs.ext4 cryptsetup btrfs mount umount \
    udevadm jq openssl arch-chroot pacman losetup swapon; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required installation command missing: $cmd"
  done
  [[ -x $LIVE_ROOT/usr/local/bin/omarchy-iso-install ]] || die "Omarchy 4.6.0 installer runtime is missing from the mounted SquashFS."
  [[ -x $LIVE_ROOT/usr/local/bin/omarchy-luks-calibrate ]] || die "Omarchy's LUKS calibration helper is missing."
  [[ -x $LIVE_ROOT/usr/local/bin/omarchy-release-install-target ]] || die "Omarchy 4.6.0 install-target release helper is missing from the mounted SquashFS."
  [[ -r "$SETUP_FORM" ]] || die "Omarchy 4.6.0 setup form is missing from both supported locations in the mounted SquashFS."
  [[ -r $LIVE_ROOT/usr/share/omarchy-iso/orchestrator/phases_impl.py ]] || die "Omarchy 4.6.0 installation engine is missing from the mounted Omarchy 4.6.0 live SquashFS."
  [[ -s $ISO_MOUNT/arch/x86_64/omarchy-root.sfs && -s $ISO_MOUNT/arch/x86_64/omarchy-root.sfs.sha256 ]] ||
    die "Omarchy's root image or its checksum is missing from the mounted ISO."
  [[ -d $LIVE_ROOT/var/cache/omarchy/mirror/offline ]] ||
    die "Omarchy's offline package mirror directory is missing from the mounted live SquashFS: $LIVE_ROOT/var/cache/omarchy/mirror/offline"
  [[ -s $LIVE_ROOT/usr/share/omarchy-iso/offline-mirror.sha256 ]] ||
    die "Omarchy's offline package-mirror checksum list is missing from the mounted live SquashFS."

  if [[ -r $LIVE_ROOT/usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source "$LIVE_ROOT/usr/share/omarchy-iso/package-targets" || die "Could not load Omarchy's package-target definitions."
    runtime_package=${OMARCHY_RUNTIME_PACKAGE:-$runtime_package}
  fi
  # The live airootfs is an ArchISO runtime, not the installed Omarchy
  # root image. Its pacman database is not a reliable source for the Omarchy
  # release version, so do not reject this supplied 4.6.0 ISO based on it.
  # SETUP_FORM was validated before loading package-targets; do not re-check a sourced variable here.
  printf 'Omarchy 4.6.0 ISO runtime assets are present; live airootfs package version is not used.\n'
  [[ $(uname -m) == "x86_64" ]] || die "This MBR installer currently supports x86_64 only."

  SCRIPT_SOURCE_DISK=$(disk_for_source "$(findmnt -no SOURCE -T "$SCRIPT_DIR" 2>/dev/null | head -n1)" || true)
  LIVE_SOURCE_DISK=$(disk_for_source "$(findmnt -no SOURCE "$ISO_MOUNT" 2>/dev/null | head -n1)" || true)
}
prepare_partition_plan() {
  local pttype rm tran table target_line primary_count max_logical n
  local alignment_sectors boot_sectors root_sectors root_bytes overlap
  local first_partition_start existing_boot existing_boot_start existing_boot_end existing_boot_type existing_boot_fs existing_boot_dev extended_line logical_target extended_part_num extended_start extended_end

  [[ $TARGET_DISK != "unknown" && -b $TARGET_DISK ]] || die "Could not identify the parent disk for $TARGET_PARTITION."
  [[ $(lsblk -dnro TYPE "$TARGET_PARTITION" 2>/dev/null) == "part" ]] || die "The selected target is not a normal disk partition."
  pttype=$(lsblk -dnro PTTYPE "$TARGET_DISK" 2>/dev/null | head -n1)
  [[ $pttype == "dos" || $pttype == "msdos" ]] || die "The target disk must use an MBR/DOS partition table; detected: ${pttype:-unknown}."

  IFS=' ' read -r rm tran < <(lsblk -dnro RM,TRAN "$TARGET_DISK" 2>/dev/null)
  [[ $rm != "1" && $tran != "usb" ]] || die "The selected target is on a removable/USB disk. Choose the internal installation disk instead."
  [[ $TARGET_DISK != "$SCRIPT_SOURCE_DISK" ]] || die "The selected target contains installer.sh. The installer USB is protected."
  [[ $TARGET_DISK != "$LIVE_SOURCE_DISK" ]] || die "The selected target is the currently booted Omarchy installation medium."

  mkdir -p "$TARGET_MOUNT" || die "Could not prepare $TARGET_MOUNT."
  if findmnt -rn -M "$TARGET_MOUNT" >/dev/null 2>&1; then
    die "$TARGET_MOUNT is already a mountpoint. Unmount it before installing."
  fi
  [[ -z $(find "$TARGET_MOUNT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] ||
    die "$TARGET_MOUNT is not empty. Clear it before installing."
  [[ ! -e $ROOT_MAPPER ]] || die "$ROOT_MAPPER already exists. Close or inspect that mapping before installing."

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] ||
    die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK") || die "Could not read the disk's logical sector size."
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))

  # Stale signatures (including LUKS headers from a failed attempt) are not
  # a blocker. The selected, unmounted partition is wiped and reformatted
  # after the user confirms the installation.
  printf 'Existing signatures on %s will be erased during installation.\n' "$TARGET_PARTITION"
  existing_boot=$(awk -F: -v n="$TARGET_PART_NUM" -v e="$TARGET_END" -v b="$boot_sectors" -v a="$alignment_sectors" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      s=$2; z=$3; sub(/s$/, "", s); sub(/s$/, "", z);
      if (s == e+1 && (z-s+1) >= b-a && (z-s+1) <= b+a) { found=$1; count++ }
    }
    END { if (count == 1) print found; else if (count > 1) exit 4 }
  ' <<<"$table") || die "More than one partition could be mistaken for the existing /boot partition."
  REUSE_BOOT_PARTITION=false
  if [[ -n $existing_boot ]]; then
    if [[ $TARGET_DISK =~ [0-9]$ ]]; then existing_boot_dev="${TARGET_DISK}p${existing_boot}"; else existing_boot_dev="${TARGET_DISK}${existing_boot}"; fi
    existing_boot_start=$(awk -F: -v n="$existing_boot" '$1 == n {v=$2; sub(/s$/, "", v); print v}' <<<"$table")
    existing_boot_end=$(awk -F: -v n="$existing_boot" '$1 == n {v=$3; sub(/s$/, "", v); print v}' <<<"$table")
    existing_boot_type=$(lsblk -dnro PARTTYPE "$existing_boot_dev" 2>/dev/null | tr '[:upper:]' '[:lower:]')
    # lsblk versions may report DOS partition types as "c", "0xc", or
    # "0x0c". Normalize these equivalent representations before comparing.
    existing_boot_type=${existing_boot_type#0x}
    existing_boot_type=${existing_boot_type#0}
    existing_boot_fs=$(blkid -s TYPE -o value "$existing_boot_dev" 2>/dev/null || true)
    existing_boot_label=$(blkid -s LABEL -o value "$existing_boot_dev" 2>/dev/null || true)
    if [[ $BOOT_FS == "FAT32" ]]; then
      # FAT32 MBR partitions may use either the CHS (0x0b) or LBA (0x0c)
      # partition type. The filesystem and OMARCHYBOOT label identify the
      # intended partition; do not reject it solely for using 0x0b.
      if [[ ! ( $existing_boot_type == "b" || $existing_boot_type == "c" ) ||
            $existing_boot_fs != "vfat" || $existing_boot_label != "OMARCHYBOOT" ]]; then
        die "Adjacent 2 GiB partition $existing_boot_dev is not the expected OMARCHYBOOT FAT32 partition (MBR type=$existing_boot_type, filesystem=$existing_boot_fs, label=$existing_boot_label)."
      fi
    else
      [[ $existing_boot_type == "0x83" && ( $existing_boot_fs == "ext4" || -z $existing_boot_fs ) ]] ||
        die "A 2 GiB partition follows the selected root, but it is not a verified ext4/MBR /boot partition for GRUB. Refusing to overwrite it."
    fi
    ! findmnt -rn -S "$existing_boot_dev" >/dev/null 2>&1 || die "The detected existing /boot partition $existing_boot_dev is mounted."
    [[ -z $(lsblk -nrpo MOUNTPOINT "$existing_boot_dev" 2>/dev/null | awk 'NF {print; exit}') ]] || die "The detected existing /boot partition $existing_boot_dev or a child is mounted."
    [[ $(lsblk -nrpo NAME "$existing_boot_dev" 2>/dev/null | wc -l) -eq 1 ]] || die "The detected existing /boot partition $existing_boot_dev has child devices; refusing to reuse it."
    ! swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$existing_boot_dev" || die "The detected existing /boot partition $existing_boot_dev is active swap."
    BOOT_PART_NUM=$existing_boot
    BOOT_PARTITION=$existing_boot_dev
    BOOT_START=$existing_boot_start
    BOOT_END=$existing_boot_end
    ROOT_END=$TARGET_END
    REUSE_BOOT_PARTITION=true
    BOOT_PART_KIND=$([[ $existing_boot -ge 5 ]] && printf logical || printf primary)
    printf 'Detected matching existing /boot partition %s; it will be reused and reformatted.\n' "$BOOT_PARTITION"
  fi

  first_partition_start=$(awk -F: '$1 ~ /^[0-9]+$/ {a=$2; sub(/s$/, "", a); if (min == "" || a < min) min=a} END {print min+0}' <<<"$table")
  (( first_partition_start > 0 )) || die "Could not determine the first partition boundary for MBR backup."
  MBR_BACKUP_SECTORS=$((first_partition_start * TARGET_SECTOR_SIZE / 512))
  (( MBR_BACKUP_SECTORS >= 1 )) || MBR_BACKUP_SECTORS=1
  (( MBR_BACKUP_SECTORS <= 16384 )) || MBR_BACKUP_SECTORS=16384

  if [[ ${REUSE_BOOT_PARTITION:-false} != true ]]; then
    BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
    BOOT_START=$((BOOT_END - boot_sectors + 1))
    ROOT_END=$((BOOT_START - 1))
  fi
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  logical_target=0
  extended_part_num=""
  if (( TARGET_PART_NUM >= 5 )); then
    logical_target=1
    # Parted -m omits the MBR primary/logical/extended type column.
    # Read the DOS extended type from lsblk, then use its partition number
    # to retrieve the exact sector boundaries from Parted.
    extended_part_num=$(lsblk -nrpo PARTN,PARTTYPE "$TARGET_DISK" 2>/dev/null |
      awk 'tolower($2) ~ /^0x0?5$/ || tolower($2) ~ /^0x0?f$/ || tolower($2) == "0x85" {print $1}')
    [[ $extended_part_num =~ ^[0-9]+$ ]] ||
      die "Could not identify exactly one MBR extended partition for the selected logical partition."
    extended_line=$(awk -F: -v n="$extended_part_num" '$1 == n {print $2 ":" $3}' <<<"$table")
    [[ -n $extended_line ]] ||
      die "The MBR extended partition is missing from Parted's partition table."
    IFS=: read -r extended_start extended_end <<<"$extended_line"
    extended_start=${extended_start%s}
    extended_end=${extended_end%s}
    [[ $extended_start =~ ^[0-9]+$ && $extended_end =~ ^[0-9]+$ ]] ||
      die "Could not read the extended partition's sector boundaries."
    (( extended_start <= TARGET_START && extended_end >= TARGET_END )) ||
      die "The extended partition does not contain the entire selected logical partition. The installer will not resize the extended partition or touch another partition."
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      (( existing_boot == TARGET_PART_NUM + 1 )) || die "The detected /boot is not the next logical partition after the selected root."
      max_logical=$(awk -F: '$1 ~ /^[0-9]+$/ && $1 >= 5 {if ($1 > max) max=$1} END {print max+0}' <<<"$table")
      (( max_logical == existing_boot && extended_start <= existing_boot_start && extended_end >= existing_boot_end )) ||
        die "The detected logical /boot is not the final logical partition fully contained by the extended partition."
    fi
  else
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      (( existing_boot >= 1 && existing_boot <= 4 )) || die "The detected /boot is not an MBR primary partition alongside the selected primary root."
    fi
  fi

  if [[ ${REUSE_BOOT_PARTITION:-false} != true ]]; then
  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" -v logical="$logical_target" -v extended="$extended_part_num" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (!(logical && $1 == extended) && a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."
  fi

  if [[ ${REUSE_BOOT_PARTITION:-false} != true ]]; then
  if (( TARGET_PART_NUM >= 5 )); then
    BOOT_PART_KIND="logical"
    max_logical=$(awk -F: '$1 ~ /^[0-9]+$/ && $1 >= 5 {if ($1 > max) max=$1} END {print max+0}' <<<"$table")
    (( max_logical == TARGET_PART_NUM )) ||
      die "The selected MBR logical partition is not the last logical partition. Creating /boot here could renumber existing partitions, so the installer will not proceed."
    BOOT_PART_NUM=$((max_logical + 1))
  else
    BOOT_PART_KIND="primary"
    primary_count=$(awk -F: '$1 ~ /^[1-4]$/ {n++} END {print n+0}' <<<"$table")
    (( primary_count < 4 )) ||
      die "All four MBR primary partition entries are occupied. A separate /boot partition cannot be added safely."
    for n in 1 2 3 4; do
      if ! awk -F: -v n="$n" '$1 == n {found=1} END {exit !found}' <<<"$table"; then
        BOOT_PART_NUM=$n
        break
      fi
    done
  fi
  [[ ${REUSE_BOOT_PARTITION:-false} == true || -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."
  fi
  if [[ ${REUSE_BOOT_PARTITION:-false} != true ]]; then
    if [[ $TARGET_DISK =~ [0-9]$ ]]; then
      BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
    else
      BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
    fi
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}
verify_install_media() {
  set_install_progress 7 "Verifying the Omarchy 4.6.0 root image and offline package mirrors..."
  mkdir -p "$INSTALL_WORK_DIR" /var/log || die "Could not create the temporary installer directory."
  chmod 700 "$INSTALL_WORK_DIR" || die "Could not secure the temporary installer directory."
  local image_dir="$ISO_MOUNT/arch/x86_64"
  local mirror_dir="$LIVE_ROOT/var/cache/omarchy/mirror/offline"
  local mirror_sums="$LIVE_ROOT/usr/share/omarchy-iso/offline-mirror.sha256"
  [[ -s "$image_dir/omarchy-root.sfs.sha256" ]] || die "Omarchy root-image checksum is missing."
  (cd "$image_dir" && sha256sum -c omarchy-root.sfs.sha256) >>"$INSTALL_LOG" 2>&1 ||
    die "Omarchy root-image checksum failed. No target partitions have been changed."
  [[ -s $mirror_sums && -d $mirror_dir ]] || die "Omarchy's offline package mirror or checksum list is missing."
  (cd "$mirror_dir" && sha256sum -c "$mirror_sums") >>"$INSTALL_LOG" 2>&1 ||
    die "Omarchy offline package-mirror verification failed. No target partitions have been changed."
  set_install_progress 10 "Root image and offline package mirrors verified."
}
restore_partition_table_backup() {
  local disk=$1 backup=$2 log_file=$3
  sfdisk --force "$disk" <"$backup" >>"$log_file" 2>&1 || return 1
  partprobe "$disk" >>"$log_file" 2>&1 || true
  udevadm settle >>"$log_file" 2>&1 || true
}

create_partition_layout() {
  local backup="$BACKUP_DIR/partition-table.before"
  local mbr_backup="$BACKUP_DIR/mbr.before"
  local plan="$INSTALL_WORK_DIR/partition-table.planned"
  local actual_table actual_root actual_boot actual_root_start actual_root_size actual_boot_start actual_boot_size
  local boot_type
  mkdir -p "$BACKUP_DIR" || die "Could not create the persistent disk-backup directory."
  chmod 700 "$BACKUP_DIR" || die "Could not secure the disk-backup directory."
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$mbr_backup" bs=512 count="$MBR_BACKUP_SECTORS" status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the original MBR boot code and embedding area."

  if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
    set_install_progress 16 "Verified existing /boot partition; preserving partition boundaries..."
    [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] || die "The selected root or detected /boot device node is missing."
    printf 'Reusing existing /boot %s; no partition-table changes will be made.\n' "$BOOT_PARTITION" | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
    return 0
  fi
  set_install_progress 12 "Preparing a complete MBR partition-table update..."
  if [[ $BOOT_FS == "FAT32" ]]; then boot_type="0c"; else boot_type="83"; fi
  if ! awk -v target="$TARGET_PARTITION" -v newpart="$BOOT_PARTITION" \
      -v root_size="$((ROOT_END - TARGET_START + 1))" \
      -v boot_start="$BOOT_START" -v boot_size="$((BOOT_END - BOOT_START + 1))" \
      -v boot_type="$boot_type" '
    {
      line=$0
      if (index(line, target " :") == 1) {
        # sfdisk may pad the value after "=" with spaces. Accept optional
        # whitespace around "=" and require exactly one target partition row.
        if (found != 0) exit 4
        if (sub(/size[[:space:]]*=[[:space:]]*[0-9]+/, "size=" root_size, line) != 1) exit 4
        found++
      }
      print line
    }
    END {
      if (found != 1) exit 5
      printf "%s : start=%s, size=%s, type=%s\n", newpart, boot_start, boot_size, boot_type
    }
  ' "$backup" >"$plan"; then
    die "Could not construct an unambiguous MBR partition-table plan. No disk changes have been made."
  fi
  if ! sfdisk --no-act "$TARGET_DISK" <"$plan" >>"$INSTALL_LOG" 2>&1; then
    tail -n 40 "$INSTALL_LOG" >>"$INSTALLER_LOG" 2>/dev/null || true
    die "The proposed MBR partition-table update failed validation. No partition changes were applied."
  fi

  STATUS_MESSAGE="Updating only the selected partition boundary and adding /boot..."
  render
  if ! sfdisk --no-reread "$TARGET_DISK" <"$plan" >>"$INSTALL_LOG" 2>&1; then
    tail -n 40 "$INSTALL_LOG" >>"$INSTALLER_LOG" 2>/dev/null || true
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "Could not safely apply the planned MBR partition-table update. No filesystem has been formatted; the original partition-table backup is at $backup."
  fi
  if ! partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1; then
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "The kernel could not reload the updated partition table. The original partition-table backup is at $backup."
  fi
  if ! udevadm settle >>"$INSTALL_LOG" 2>&1; then
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "udevadm could not settle after the partition-table update. The original partition-table backup is at $backup."
  fi
  actual_table=$(sfdisk --dump "$TARGET_DISK" 2>>"$INSTALL_LOG") || {
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "Could not verify the updated MBR partition table. The original backup is at $backup."
  }
  actual_root=$(grep -F "$TARGET_PARTITION :" <<<"$actual_table" || true)
  actual_boot=$(grep -F "$BOOT_PARTITION :" <<<"$actual_table" || true)
  # sfdisk --dump aligns numeric values with whitespace after "=".
  # Accept that documented output formatting instead of treating valid
  # boundaries as missing values.
  actual_root_start=$(sed -nE 's/.*start=[[:space:]]*([0-9]+).*/\1/p' <<<"$actual_root")
  actual_root_size=$(sed -nE 's/.*size=[[:space:]]*([0-9]+).*/\1/p' <<<"$actual_root")
  actual_boot_start=$(sed -nE 's/.*start=[[:space:]]*([0-9]+).*/\1/p' <<<"$actual_boot")
  actual_boot_size=$(sed -nE 's/.*size=[[:space:]]*([0-9]+).*/\1/p' <<<"$actual_boot")
  {
    printf '\n===== MBR boundary verification =====\n'
    printf 'Disk: %s\nSelected partition: %s\nNew boot partition: %s\n' "$TARGET_DISK" "$TARGET_PARTITION" "$BOOT_PARTITION"
    printf 'Expected selected: start=%s size=%s\n' "$TARGET_START" "$((ROOT_END - TARGET_START + 1))"
    printf 'Actual selected:   start=%s size=%s\n' "${actual_root_start:-UNPARSED}" "${actual_root_size:-UNPARSED}"
    printf 'Expected boot:     start=%s size=%s\n' "$BOOT_START" "$((BOOT_END - BOOT_START + 1))"
    printf 'Actual boot:       start=%s size=%s\n' "${actual_boot_start:-UNPARSED}" "${actual_boot_size:-UNPARSED}"
    printf '%s\n' '--- sfdisk read-back ---' "$actual_table" '--- end read-back ---'
  } | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
  if [[ $actual_root_start != "$TARGET_START" ||
        $actual_root_size != "$((ROOT_END - TARGET_START + 1))" ||
        $actual_boot_start != "$BOOT_START" ||
        $actual_boot_size != "$((BOOT_END - BOOT_START + 1))" ]]; then
    printf 'Partition-table restoration requested from: %s\n' "$backup" | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
    if restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG"; then
      printf 'Original partition table restoration: SUCCESS\n' | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
    else
      printf 'Original partition table restoration: FAILED -- preserve backup %s\n' "$backup" | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
    fi
    die "The written MBR boundaries do not match the verified plan. Expected and actual values are recorded in $INSTALLER_LOG; backup: $backup."
  fi
  if [[ ! -b $TARGET_PARTITION || ! -b $BOOT_PARTITION ]]; then
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "The new partition device nodes did not appear. The original partition-table backup is at $backup; reboot the live USB before retrying."
  fi
  set_install_progress 16 "Partition boundaries verified. Preparing the filesystems..."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  set_install_progress 18 "Formatting /boot and creating the encrypted root..."
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not clear the selected partition signatures. Reboot before retrying."
  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHYBOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not format the new FAT32 /boot partition."
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not format the new ext4 /boot partition."
  fi
  # Mirror the helper's real diagnostic to the USB log as well. Previously
  # its output went only to /var/log/omarchy-install.log, hiding the cause.
  local luks_log="$INSTALL_WORK_DIR/luks-format.log" luks_rc=0
  # Run Omarchy 4.6.0's exact calibration module with the live host's
  # Python instead of chroot-executing its thin /usr/local/bin wrapper.
  # The wrapper can be present (-x) yet fail under chroot if its interpreter
  # cannot be resolved there; the module itself is pure Python + host tools.
  local luks_module="$LIVE_ROOT/usr/share/omarchy-iso/orchestrator/luks_calibration.py"
  [[ -r "$luks_module" ]] || die "Omarchy's LUKS calibration module is missing: $luks_module"
  if printf '%s' "$PASSWORD" | python3 "$luks_module" format "$TARGET_PARTITION" >"$luks_log" 2>&1; then
    tee -a "$INSTALL_LOG" "$INSTALLER_LOG" <"$luks_log" >/dev/null
  else
    luks_rc=$?
    tee -a "$INSTALL_LOG" "$INSTALLER_LOG" <"$luks_log" >/dev/null
    printf 'LUKS helper exit status: %s; target: %s\n' "$luks_rc" "$TARGET_PARTITION" | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
    die "Omarchy's LUKS2 formatting helper failed. Exact helper output is recorded above; do not retry until the target partition is inspected."
  fi
  if ! printf '%s' "$PASSWORD" | cryptsetup open --key-file=- --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1; then
    die "Could not open the new LUKS2 container with the installation password."
  fi
  ROOT_MAPPER_OWNED=true
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG") ||
    die "Could not read the new LUKS UUID."
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."
  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not create Btrfs inside the LUKS2 container."
  mkdir -p "$top" || die "Could not create the temporary Btrfs mountpoint."
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the new Btrfs filesystem."
  BTRFS_TOP_OWNED=true
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1 || die "Could not create the @ subvolume."
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1 || die "Could not create the @home subvolume."
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1 || die "Could not create the @log subvolume."
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1 || die "Could not create the @pkg subvolume."
  umount "$top" >>"$INSTALL_LOG" 2>&1 || die "Could not unmount the Btrfs top-level mount."
  BTRFS_TOP_OWNED=false
  mkdir -p "$TARGET_MOUNT" || die "Could not create the target mountpoint."
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @ root subvolume."
  TARGET_MOUNT_OWNED=true
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot" ||
    die "Could not create Omarchy's target mount directories."
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @home subvolume."
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @log subvolume."
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @pkg subvolume."
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not mount the FAT32 /boot partition."
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not mount the ext4 /boot partition."
  fi
  set_install_progress 30 "Encrypted Btrfs root and /boot are mounted. Preparing Omarchy..."
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r $LIVE_ROOT/usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source "$LIVE_ROOT/usr/share/omarchy-iso/package-targets" || die "Could not load Omarchy's package-target definitions."
    runtime_package=${OMARCHY_RUNTIME_PACKAGE:-$runtime_package}
    settings_package=${OMARCHY_SETTINGS_PACKAGE:-$settings_package}
  fi

  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  jq -n \
    --arg username "$USERNAME" \
    --arg password "$PASSWORD" \
    --arg password_hash "$PASSWORD_HASH" \
    --arg hostname "$HOSTNAME" \
    --arg timezone "$TIMEZONE" \
    --arg keyboard "$KEYBOARD_MAP" \
    --arg input_method "${KEYBOARD_INPUT_METHOD:-none}" \
    --arg xkb_layout "${KEYBOARD_XKB_LAYOUT:-}" \
    --arg boot "$BOOT_PARTITION" \
    --arg root "$TARGET_PARTITION" \
    --arg luks_uuid "$LUKS_UUID" \
    --arg runtime "$runtime_package" \
    --arg settings "$settings_package" \
    --arg target_mount "$TARGET_MOUNT" \
    '{
      "app_config": null,
      "archinstall-language": "English",
      "auth_config": {},
      "audio_config": {"audio":"pipewire"},
      "bootloader_config": {"bootloader":"Limine","uki":false,"removable":false},
      "custom_commands": [],
      "omarchy_install": {
        "input_method": $input_method,
        "input_xkb_layout": $xkb_layout,
        "language": "en",
        "mode": "protected",
        "target_mount": $target_mount,
        "boot": {
          "loader": "limine",
          "esp_mount": "/boot",
          "esp_path": "/EFI/limine",
          "efi_binary": "limine_x64.efi",
          "enable_fallback": true
        },
        "storage": {
          "esp_device": $boot,
          "root_device": $root,
          "root_mapper": "/dev/mapper/omarchy_root",
          "luks_uuid": $luks_uuid,
          "kernel": "linux-omarchy"
        }
      },
      "disk_config": {"config_type":"pre_mounted_config","mountpoint":$target_mount},
      "hostname": $hostname,
      "kernels": ["linux-omarchy"],
      "network_config": {"type":"iso"},
      "ntp": true,
      "parallel_downloads": 8,
      "script": null,
      "services": [],
      "swap": true,
      "timezone": $timezone,
      "locale_config": {
        "kb_layout": $keyboard,
        "sys_enc": "UTF-8",
        "sys_lang": "en_US.UTF-8"
      },
      "mirror_config": {
        "custom_repositories": [],
        "custom_servers": [
          {"url":"https://mirror.omarchy.org/$repo/os/$arch"},
          {"url":"https://mirror.rackspace.com/archlinux/$repo/os/$arch"},
          {"url":"https://geo.mirror.pkgbuild.com/$repo/os/$arch"}
        ],
        "mirror_regions": {},
        "optional_repositories": []
      },
      "packages": ["base-devel","git","omarchy-keyring",$settings,$runtime],
      "profile_config": {"gfx_driver":null,"greeter":null,"profile":{}},
      "version": "3.0.9"
    }' >"$INSTALL_CONFIG" || die "Could not create the Omarchy installation configuration."

  jq -n \
    --arg username "$USERNAME" \
    --arg password "$PASSWORD" \
    --arg password_hash "$PASSWORD_HASH" \
    '{
      "encryption_password": $password,
      "root_enc_password": $password_hash,
      "users": [{
        "enc_password": $password_hash,
        "groups": [],
        "sudo": true,
        "username": $username
      }]
    }' >"$INSTALL_CREDS" || die "Could not create the Omarchy credentials file."
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS" || die "Could not secure the Omarchy configuration and credentials."
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY' || die "Could not write the temporary Omarchy installation runner."
import os
import sys
import subprocess
import shutil
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

# The ISO is mounted, not extracted. Point the official engine at its root image.
media = Path("/run/omarchy-mbr-installer/iso")
phases.ROOT_IMAGE_DIR = media / "arch" / "x86_64"
phases.ROOT_IMAGE = phases.ROOT_IMAGE_DIR / "omarchy-root.sfs"
phases.BOOT_MEDIUM_MOUNT = media

# Arch Live is the host, not Omarchy's systemd live session. Preserve the
# official pre-format verification gate with direct checks of the exact files.
def verify_mounted_media(ctx):
    image = phases.ROOT_IMAGE
    subprocess.run(["sha256sum", "-c", image.name + ".sha256"],
                   cwd=str(image.parent), check=True)
    sums = phases.MIRROR_SUMS
    mirror = phases.OFFLINE_MIRROR
    subprocess.run(["sha256sum", "-c", str(sums)],
                   cwd=str(mirror), check=True)
phases.verify_install_medium = verify_mounted_media

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path(os.environ.get("OMARCHY_TARGET_MOUNT", "/mnt"))

original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if bootloader == "GRUB":
        return
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=Path(boot_device)))

phases._install_pre_mounted_limine = install_pre_mounted_limine

if bootloader == "GRUB":
    original_write_fstab = phases._write_pre_mounted_fstab
    original_validate_fstab = phases._validate_pre_mounted_filesystems

    def write_ext4_fstab(ctx):
        original_write_fstab(ctx)
        fstab = ctx.target / "etc/fstab"
        lines = []
        for line in fstab.read_text().splitlines():
            fields = line.split()
            if len(fields) >= 6 and fields[1] == "/boot":
                fields[2] = "ext4"
                fields[3] = "defaults"
                fields[5] = "2"
                line = "\t".join(fields)
            lines.append(line)
        fstab.write_text("\n".join(lines) + "\n")

    def validate_ext4_fstab(ctx):
        fstab = ctx.target / "etc/fstab"
        original_text = fstab.read_text()
        temporary_lines = []
        for line in original_text.splitlines():
            fields = line.split()
            if len(fields) >= 6 and fields[1] == "/boot":
                fields[2] = "vfat"
                fields[3] = "umask=0077"
                fields[5] = "2"
                line = "\t".join(fields)
            temporary_lines.append(line)
        fstab.write_text("\n".join(temporary_lines) + "\n")
        try:
            original_validate_fstab(ctx)
        finally:
            fstab.write_text(original_text)
        result = subprocess.run(
            ["findmnt", "-n", "-o", "FSTYPE", str(ctx.target / "boot")],
            capture_output=True, text=True, check=True,
        )
        if result.stdout.strip() != "ext4":
            raise RuntimeError(f"GRUB /boot must be ext4, found {result.stdout.strip()!r}")

    phases._write_pre_mounted_fstab = write_ext4_fstab
    phases._validate_pre_mounted_filesystems = validate_ext4_fstab

    original_finalize_limine = phases.finalize_limine_boot

    def finalize_limine_for_grub(ctx):
        real_run = subprocess.run

        def run_without_limine_mbr(*run_args, **run_kwargs):
            command = run_args[0] if run_args else run_kwargs.get("args")
            if (
                isinstance(command, (list, tuple))
                and len(command) >= 3
                and command[0] == "arch-chroot"
                and command[1] == str(ctx.target)
                and command[2] == "limine-install"
            ):
                print("Skipping Limine MBR installation because GRUB was selected.")
                return subprocess.CompletedProcess(command, 0)
            return real_run(*run_args, **run_kwargs)

        subprocess.run = run_without_limine_mbr
        try:
            return original_finalize_limine(ctx)
        finally:
            subprocess.run = real_run

    phases.finalize_limine_boot = finalize_limine_for_grub

# Omarchy 4.6.0 queues Xbox-controller packages for the final hardware-package flush.
# They are optional; if either half of the signed prebuilt pair is absent from
# this ISO's configured sync repositories, don't let that optional feature abort
# the whole system configuration. Keep the official helper and all other queued
# packages unchanged.
_original_run_system_finalizer = phases.run_system_finalizer

def _run_system_finalizer_with_optional_xpadneo_guard(ctx):
    helper = ctx.target / "usr/share/omarchy/install/helpers/flush-packages.sh"
    if helper.is_file():
        source = helper.read_text()
        guard_marker = "# MBR installer: optional Xbox package availability guard"
        if guard_marker not in source:
            guard = r"""# MBR installer: optional Xbox package availability guard
if [[ -n ${OMARCHY_PKG_QUEUE_FILE:-} && -s $OMARCHY_PKG_QUEUE_FILE ]]; then
  if ! pacman -Si linux-omarchy-xpadneo >/dev/null 2>&1 ||
     ! pacman -Si xpadneo >/dev/null 2>&1; then
    filtered_queue="${OMARCHY_PKG_QUEUE_FILE}.mbr-filter.$$"
    if ! awk '$0 != "linux-omarchy-xpadneo" && $0 != "xpadneo"' "$OMARCHY_PKG_QUEUE_FILE" >"$filtered_queue"; then
      rm -f "$filtered_queue"
      echo "ERROR: Could not filter unavailable optional Xbox-controller packages." >&2
      exit 1
    fi
    if ! cmp -s "$filtered_queue" "$OMARCHY_PKG_QUEUE_FILE"; then
      echo "WARNING: Xbox-controller support skipped: linux-omarchy-xpadneo and/or xpadneo is unavailable in this ISO's configured repositories." >&2
      cat "$filtered_queue" >"$OMARCHY_PKG_QUEUE_FILE"
    fi
    rm -f "$filtered_queue"
  fi
fi
"""
            helper.write_text(guard + "\n" + source)
    return _original_run_system_finalizer(ctx)

# On x86_64, Omarchy 4.6.0's system finalizer switches pacman from
# the unsigned offline mirror to signed repositories. The ISO starts building
# the per-machine target keyring in prepare_live, but normally joins/installs
# it later during validation. Install it before the finalizer can invoke pacman.
# Keep the official ARM runtime-managed path unchanged.
_original_run_system_finalizer_with_keyring = _run_system_finalizer_with_optional_xpadneo_guard

def _run_system_finalizer_with_ready_keyring(ctx):
    if not phases._runtime_populates_target_keyring(ctx.target):
        phases._join_target_keyring_init(ctx)
    return _original_run_system_finalizer_with_keyring(ctx)

phases.run_system_finalizer = _run_system_finalizer_with_ready_keyring

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    mbr_backup = os.environ["OMARCHY_MBR_BACKUP"]
    backup_sectors = int(os.environ.get("OMARCHY_MBR_BACKUP_SECTORS", "1"))
    try:
        if not (target / "usr/bin/grub-install").is_file() or not (target / "usr/bin/os-prober").is_file():
            subprocess.run(
                ["arch-chroot", str(target), "pacman", "-S", "--noconfirm", "--needed", "grub", "os-prober"],
                check=True,
            )

        cmdline_path = target / "etc/kernel/cmdline"
        if not cmdline_path.is_file():
            raise RuntimeError(f"{cmdline_path} is missing")
        cmdline = " ".join(cmdline_path.read_text().split())
        required = (
            f"cryptdevice=UUID={luks_uuid}:omarchy_root",
            "root=/dev/mapper/omarchy_root",
            "rootflags=subvol=@",
        )
        for token in required:
            if token not in cmdline:
                raise RuntimeError(f"Omarchy kernel command line is missing {token!r}")

        kernel_files = sorted((target / "boot").glob("vmlinuz-*"))
        if not kernel_files:
            subprocess.run(["arch-chroot", str(target), "mkinitcpio", "-P"], check=True)
            kernel_files = sorted((target / "boot").glob("vmlinuz-*"))
        if not kernel_files:
            raise RuntimeError("No kernel image was produced in /boot")
        kernel_file = kernel_files[0].name
        kernel_suffix = kernel_file.removeprefix("vmlinuz-")
        initrd = target / "boot" / f"initramfs-{kernel_suffix}.img"
        if not initrd.is_file():
            raise RuntimeError(f"Matching initramfs is missing: {initrd.name}")

        boot_uuid = subprocess.check_output(
            ["blkid", "-s", "UUID", "-o", "value", boot_partition], text=True
        ).strip()
        if not boot_uuid:
            raise RuntimeError("Could not read the /boot UUID")

        grub_dir = target / "etc/grub.d"
        grub_dir.mkdir(parents=True, exist_ok=True)
        custom = grub_dir / "09_omarchy"
        custom.write_text(
            "#!/bin/sh\n"
            "cat <<'OMARCHY_GRUB_EOF'\n"
            "menuentry 'Omarchy 4.6.0' --class arch --class gnu-linux --class gnu {\n"
            "    insmod part_msdos\n"
            "    insmod ext2\n"
            f"    search --no-floppy --fs-uuid --set=root {boot_uuid}\n"
            f"    linux /{kernel_file} {cmdline}\n"
            f"    initrd /{initrd.name}\n"
            "}\n"
            "OMARCHY_GRUB_EOF\n"
        )
        custom.chmod(0o755)

        defaults = target / "etc/default/grub"
        with defaults.open("a") as stream:
            stream.write(
                "\n# Omarchy 4.6.0 MBR installer\n"
                "GRUB_DEFAULT=0\n"
                "GRUB_TIMEOUT=5\n"
                "GRUB_DISABLE_LINUX_UUID=true\n"
                "GRUB_DISABLE_OS_PROBER=false\n"
                f'GRUB_CMDLINE_LINUX="{cmdline}"\n'
            )

        subprocess.run(
            ["arch-chroot", str(target), "grub-mkconfig", "-o", "/boot/grub/grub.cfg"],
            check=True,
        )
        grub_cfg = target / "boot/grub/grub.cfg"
        generated = grub_cfg.read_text()
        if "menuentry 'Omarchy 4.6.0'" not in generated or f"cryptdevice=UUID={luks_uuid}:omarchy_root" not in generated:
            raise RuntimeError("Generated GRUB configuration does not contain the encrypted Omarchy boot entry")
        if not any("Windows" in line for line in generated.splitlines()):
            print("WARNING: os-prober did not add a Windows menu entry. Omarchy installation will continue; Windows boot integration can be configured later.")

        subprocess.run(
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        try:
            subprocess.run(
                ["dd", f"if={mbr_backup}", f"of={disk}", "bs=446", "count=1", "conv=notrunc", "status=none"],
                check=True,
            )
            if backup_sectors > 1:
                subprocess.run(
                    ["dd", f"if={mbr_backup}", f"of={disk}", "bs=512", "skip=1", "seek=1",
                     f"count={backup_sectors - 1}", "conv=notrunc", "status=none"],
                    check=True,
                )
            print("Restored the original MBR boot code and embedding area after GRUB setup failed.")
        except Exception as fallback_error:
            try:
                saved = Path("/var/log/omarchy-mbr-before.bin")
                shutil.copy2(mbr_backup, saved)
                print(f"Saved the original MBR backup to {saved}", file=sys.stderr)
            except Exception:
                pass
            print(f"WARNING: boot-code recovery also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER" || die "Could not secure the temporary Omarchy installation runner."
}



run_official_install() {
  # The official orchestrator invokes release helpers by command name.
  # Prefer the exact 4.6.0 live-runtime helpers over the host PATH.
  export PATH="$LIVE_ROOT/usr/local/bin:$PATH"

  # The official 4.6.0 orchestrator uses fixed /usr/share paths. The runtime
  # is mounted read-only under $LIVE_ROOT, so expose those exact directories
  # to host Python without copying or modifying the SquashFS.
  mount_omarchy_runtime_path() {
    local source=$1 target=$2 label=$3
    [[ -d $source ]] || die "Required Omarchy runtime directory is missing: $source"
    if [[ -e $target ]]; then
      [[ -d $target ]] || die "Cannot expose $label: $target exists and is not a directory."
      [[ -z $(find "$target" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] ||
        die "Cannot expose $label safely: $target is not empty."
    else
      mkdir -p "$target" || die "Could not create runtime mountpoint: $target"
      case "$target" in
        /usr/share/omarchy-iso) OMARCHY_ISO_PATH_DIR_CREATED=true ;;
        /usr/share/omarchy) OMARCHY_PATH_DIR_CREATED=true ;;
      esac
    fi
    mount --bind "$source" "$target" || die "Could not expose Omarchy runtime directory $source at $target."
    case "$target" in
      /usr/share/omarchy-iso) OMARCHY_ISO_PATH_BIND_OWNED=true ;;
      /usr/share/omarchy) OMARCHY_PATH_BIND_OWNED=true ;;
    esac
  }

  mount_omarchy_runtime_path "$LIVE_ROOT/usr/share/omarchy-iso" /usr/share/omarchy-iso "ISO orchestrator"
  mount_omarchy_runtime_path "$LIVE_ROOT/usr/share/omarchy" /usr/share/omarchy "Omarchy runtime"

  # The 4.6.0 orchestrator/pacman configuration references this absolute
  # host path. Expose the ISO's read-only SquashFS mirror at that exact path.
  local offline_mirror_source="$LIVE_ROOT/var/cache/omarchy/mirror/offline"
  local offline_mirror_target="/var/cache/omarchy/mirror/offline"
  [[ -d $offline_mirror_source ]] || die "Omarchy's offline package mirror is missing: $offline_mirror_source"
  if mountpoint -q "$offline_mirror_target"; then
    die "Refusing to replace an existing mount at $offline_mirror_target."
  fi
  if [[ -e $offline_mirror_target ]]; then
    [[ -d $offline_mirror_target ]] || die "Offline mirror mountpoint exists but is not a directory: $offline_mirror_target"
    [[ -z $(find "$offline_mirror_target" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] ||
      die "Offline mirror mountpoint is not empty; refusing to hide existing contents: $offline_mirror_target"
  else
    mkdir -p "$offline_mirror_target" || die "Could not create offline mirror mountpoint: $offline_mirror_target"
  fi
  mount --bind "$offline_mirror_source" "$offline_mirror_target" || die "Could not expose the ISO offline mirror at $offline_mirror_target."
  OFFLINE_MIRROR_BIND_OWNED=true
  mount -o remount,bind,ro "$offline_mirror_target" || die "Could not make the exposed offline package mirror read-only."

  export OMARCHY_PATH="/usr/share/omarchy"
  export OMARCHY_INSTALL="/usr/share/omarchy/install"
  if [[ -r $LIVE_ROOT/root/omarchy_mirror ]]; then export OMARCHY_MIRROR="$(cat "$LIVE_ROOT/root/omarchy_mirror")"; fi
  if [[ -r $LIVE_ROOT/root/omarchy_iso_ref ]]; then export OMARCHY_ISO_REF="$(cat "$LIVE_ROOT/root/omarchy_iso_ref")"; fi
  if [[ -r $LIVE_ROOT/usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source "$LIVE_ROOT/usr/share/omarchy-iso/package-targets" || die "Could not load Omarchy's package-target definitions."
    export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE
    [[ -n ${OMARCHY_NVIM_PACKAGE:-} ]] && export OMARCHY_NVIM_PACKAGE || true
  fi
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_INSTALL_STATE_DIR="/run/omarchy-install"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_TARGET_MOUNT="$TARGET_MOUNT"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"
  export OMARCHY_MBR_BACKUP="$BACKUP_DIR/mbr.before"
  export OMARCHY_MBR_BACKUP_SECTORS="$MBR_BACKUP_SECTORS"

  write_official_runner
  touch "$INSTALL_LOG" || die "Could not create the Omarchy installation log."
  mkdir -p /run/omarchy-install || die "Could not create the Omarchy runtime state directory."
  # Run the official 4.6.0 Python orchestrator in the running Arch Live
  # environment. Its Python/archinstall dependencies belong to Arch Live;
  # they must not be looked up inside the separately mounted SquashFS.
  # The prepared target already lives at $TARGET_MOUNT, and both official
  # pre-mounted configuration paths are set to that exact location.
  : > "$INSTALL_LOG" || die "Could not reset the Omarchy installation log."
  # Keep the outer full-screen interface clean. Capture every byte of the
  # official Python installer stdout/stderr in BOTH logs, not just a tail.
  printf '\n===== Omarchy Python installer started: %s =====\n' "$(date --iso-8601=seconds 2>/dev/null || date)" >>"$OMARCHY_INSTALLER_LOG"
  if python3 "$INSTALL_RUNNER" 2>&1 | tee -a "$INSTALL_LOG" "$OMARCHY_INSTALLER_LOG" >/dev/null; then
    printf '===== Omarchy Python installer completed successfully =====\n' >>"$OMARCHY_INSTALLER_LOG"
  else
    local install_rc=$?
    printf '===== Omarchy Python installer failed (exit %s) =====\n' "$install_rc" >>"$OMARCHY_INSTALLER_LOG"
    die "Omarchy 4.6.0 Python installer failed in Arch Live (exit code $install_rc). Full output: $OMARCHY_INSTALLER_LOG" "$install_rc"
  fi
}
perform_installation() {
  set_install_progress 1 "Starting Omarchy 4.6.0 installation..."
  set_install_progress 3 "Checking the mounted Omarchy 4.6.0 runtime..."
  check_official_runtime
  set_install_progress 5 "Checking the selected partition and MBR layout..."
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."
  if [[ ${VERIFY_MEDIA:-true} == true ]]; then
    verify_install_media
  else
    printf 'User skipped root-image and offline package-mirror verification. These checks were NOT passed.\n' | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
  fi
  create_partition_layout
  format_and_mount_target
  set_install_progress 32 "Writing the Omarchy installation configuration..."
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH
  set_install_progress 35 "Starting the official Omarchy 4.6.0 installer..."
  run_official_install
}
render() {
  $TTY_OK || return 0
  local i left line
  if [[ ${SCREEN_DRAWN:-false} == false ]]; then
    printf '\033[2J\033[H'
    SCREEN_DRAWN=true
  else
    printf '\033[H'
  fi
  left=$(((TERM_COLS - BOX_W) / 2))
  (( left < 0 )) && left=0
  pad=$(printf '%*s' "$left" '')

  printf '%s%s┌%s┐%s\n' "$pad" "$RED" "$(repeat_char '─' "$((BOX_W - 2))")" "$RESET"
  frame_line "$GREEN" "$APP_NAME"
  frame_rule
  if [[ ${PAGE:-welcome} == partition ]]; then
    frame_line "$GREEN" "SELECT INSTALLATION PARTITION"
    frame_line "$WHITE" "Choose the existing partition for Omarchy 4.6.0."
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      frame_line "$RED" "Selected root and verified existing /boot will be reformatted."
    else
      frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
    fi
    frame_rule
    if (("${#PARTITIONS[@]}" == 0)); then
      frame_line "$RED" "No partitions were detected."
    else
      for i in "${!PARTITIONS[@]}"; do
        IFS='|' read -r part_name part_size part_fs <<<"${PARTITIONS[i]}"
        frame_line "$WHITE" " [$((i + 1))]  $part_name  $part_size  ${part_fs:-unknown}"
      done
    fi
    frame_rule
    frame_line "$GREEN" "STATUS"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Select a partition number.}"
    frame_line "$WHITE" "Enter the number at the prompt below the frame."
  elif [[ ${PAGE:-welcome} == bootloader ]]; then
    frame_line "$GREEN" "SELECT BOOTLOADER"
    frame_line "$WHITE" "[1] Limine — 2 GiB FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — 2 GiB ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Omarchy's username rules apply; reserved names are not allowed."
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Enter a username.}"
  elif [[ ${PAGE:-welcome} == password ]]; then
    frame_line "$GREEN" "SET PASSWORD"
    frame_line "$WHITE" "One password will be used for your user, root and LUKS."
    frame_line "$WHITE" "A * is shown for each character typed."
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Enter a strong password.}"
  elif [[ ${PAGE:-welcome} == keyboard ]]; then
    frame_line "$GREEN" "SELECT KEYBOARD LAYOUT"
    frame_line "$WHITE" "Choose the layout for the installed system."
    frame_rule
    local shown=0
    for i in "${!KEYBOARD_MATCH_LABELS[@]}"; do
      (( shown < 8 )) || break
      frame_line "$WHITE" " [$((i + 1))] ${KEYBOARD_MATCH_LABELS[i]}"
      shown=$((shown + 1))
    done
    frame_line "$WHITE" "Search: ${KEYBOARD_FILTER:-all layouts}"
    (("${#KEYBOARD_MATCH_LABELS[@]}" > 0)) || frame_line "$RED" "No matches. Search again with S."
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Select a layout number.}"
  elif [[ ${PAGE:-welcome} == timezone ]]; then
    frame_line "$GREEN" "SELECT TIMEZONE"
    frame_line "$WHITE" "Search the official system timezone list."
    frame_rule
    frame_line "$WHITE" "Search: ${TIMEZONE_FILTER:-all timezones}"
    (("${#TIMEZONE_MATCHES[@]}" > 0)) || frame_line "$RED" "No matches. Search again with S."
    local shown=0
    for i in "${!TIMEZONE_MATCHES[@]}"; do
      (( shown < 8 )) || break
      frame_line "$WHITE" " [$((i + 1))] ${TIMEZONE_MATCHES[i]}"
      shown=$((shown + 1))
    done
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Enter a number, or type S to search.}"
  elif [[ ${PAGE:-welcome} == summary ]]; then
    frame_line "$GREEN" "REVIEW INSTALLATION"
    frame_line "$WHITE" "Partition : ${TARGET_PARTITION:-unset} (${TARGET_SIZE:-?}, current: ${TARGET_FS:-unknown})"
    frame_line "$WHITE" "Boot      : ${BOOT_PARTITION:-pending} (${BOOT_SIZE_LABEL} ${BOOT_FS:-unset})"
    frame_line "$WHITE" "Root      : ${ROOT_SIZE_LABEL} (LUKS2 containing Btrfs)"
    frame_line "$WHITE" "Subvols   : @, @home, @log, @pkg"
    frame_line "$WHITE" "Drive     : ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "Bootloader: ${BOOTLOADER:-unset}"
    if [[ $BOOTLOADER == "GRUB" ]]; then
      frame_line "$WHITE" "Windows   : GRUB detection is best-effort; it can be configured later."
    fi
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      frame_line "$WHITE" "Existing /boot: ${BOOT_PARTITION} (${BOOT_FS}); partition boundaries stay unchanged."
    else
      frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    fi
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "Installation Progress - ${INSTALL_PROGRESS}%"
    draw_progress_bar
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset}"
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      frame_line "$WHITE" "Reusing /boot: ${BOOT_PARTITION} (${BOOT_FS}, ${BOOT_SIZE_LABEL})"
    else
      frame_line "$WHITE" "New /boot: ${BOOT_PARTITION:-pending} (${BOOT_FS:-unset}, ${BOOT_SIZE_LABEL})"
    fi
    frame_line "$WHITE" "Root: LUKS2 containing Btrfs"
    frame_line "$WHITE" "Installer log: $INSTALLER_LOG"
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot when ready."
    frame_line "$WHITE" "The official Omarchy dashboard handles the final reboot prompt."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_line "$WHITE" "Reason: ${FAILURE_REASON:-not captured}"
    frame_line "$WHITE" "Stage: ${FAILURE_STAGE:-unknown}"
    frame_line "$WHITE" "Exit code: ${FAILURE_EXIT_CODE:-unknown}"
    frame_rule
    frame_line "$WHITE" "Last installer output:"
    if [[ -n ${FAILURE_LOG_TAIL//[[:space:]]/} ]]; then
      while IFS= read -r error_line; do
        [[ -n $error_line ]] && frame_line "$WHITE" "$error_line"
      done <<<"$FAILURE_LOG_TAIL"
    else
      frame_line "$WHITE" "No recent output captured; consult the full log."
    fi
    frame_line "$WHITE" "Installer log: $INSTALLER_LOG"
    frame_line "$WHITE" "Omarchy output: $OMARCHY_INSTALLER_LOG"
    frame_line "$WHITE" "Do not assume the target is bootable."
    frame_line "$WHITE" "Boot-code recovery depends on the selected bootloader; see the log."
  else
    frame_line "$GREEN" "SYSTEM OVERVIEW"
    frame_line "$WHITE" "ISO       $ISO"
    frame_line "$WHITE" "Boot mode $BOOT_MODE"
    frame_line "$WHITE" "Target    Not selected"
    frame_rule
    frame_line "$GREEN" "INSTALLATION STAGES"
    for i in "${!STAGES[@]}"; do
      frame_line "$WHITE" "[${STAGE_STATE[i]}] ${STAGES[i]}"
      frame_line "$WHITE" "       ${STAGE_NOTE[i]}"
    done
    frame_rule
    frame_line "$GREEN" "DETECTED STORAGE"
    while IFS= read -r line; do frame_line "$WHITE" "$line" hard; done <<<"$DISK_ROWS"
    frame_rule
    frame_line "$GREEN" "STATUS"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing...}"
    if [[ ${MENU_ACTIVE:-false} == true ]]; then
      frame_line "$GREEN" " [ P ]  PROCEED          [ C ]  CANCEL"
      frame_line "$WHITE" "Select with P or C."
    fi
  fi
  printf '%s%s└%s┘%s\n' "$pad" "$RED" "$(repeat_char '─' "$((BOX_W - 2))")" "$RESET"
  printf '\033[J'
}

set_stage() {
  local index=$1 state=$2 note=$3
  STAGE_STATE[index]=$state
  STAGE_NOTE[index]=$note
  render
}

STATUS_MESSAGE="Starting safe preflight..."
render
set_stage 0 " OK " "Running as root; required utilities are available."
set_stage 1 " OK " "ISO mounted read-only; live SquashFS and setup form located."

if [[ $BOOT_MODE != "Legacy BIOS" ]]; then
  set_stage 2 "FAIL" "Reboot the live USB in Legacy/CSM mode."
  STATUS_MESSAGE="Preflight stopped: Legacy BIOS is required."
  render
  $TTY_OK && { printf '\nPress Enter to exit...'; read -r _ </dev/tty; }
  exit 1
fi
set_stage 2 " OK " "Legacy BIOS detected."
STATUS_MESSAGE="Checking Omarchy 4.6.0 runtime and installation dependencies..."
render
check_official_runtime
set_stage 1 " OK " "ISO, live runtime, installer engine, helpers and host dependencies verified."
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Select a target partition and bootloader to run preflight checks."
STATUS_MESSAGE="Ready. No partitions mounted, formatted, or changed."
MENU_ACTIVE=true
render

if $TTY_OK; then
  while true; do
    IFS= read -r -n1 choice </dev/tty || choice=""
    case "${choice,,}" in
      p)
        MENU_ACTIVE=false
        mapfile -t PARTITIONS < <(lsblk -rpn -o NAME,SIZE,TYPE,FSTYPE 2>/dev/null | awk '$3 == "part" { printf "%s|%s|%s\n", $1, $2, $4 }')
        PAGE=partition
        STATUS_MESSAGE="Select the partition number."
        render
        if (("${#PARTITIONS[@]}" == 0)); then
          printf '\nNo partitions available. Press Enter to return...'
          read -r _ </dev/tty
          PAGE=welcome
          MENU_ACTIVE=true
          STATUS_MESSAGE="No partitions detected."
          render
          continue
        fi
        printf '\nPartition number (or C to cancel): '
        IFS= read -r selection </dev/tty
        if [[ ${selection,,} == c ]]; then
          PAGE=welcome
          MENU_ACTIVE=true
          STATUS_MESSAGE="Returned to the welcome screen. No disks were changed."
          render
          continue
        fi
        if [[ $selection =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#PARTITIONS[@]} )); then
          IFS='|' read -r TARGET_PARTITION TARGET_SIZE TARGET_FS <<<"${PARTITIONS[selection-1]}"
          TARGET_DISK="$(lsblk -no PKNAME "$TARGET_PARTITION" 2>/dev/null | head -n1)"
          [[ -n $TARGET_DISK ]] && TARGET_DISK="/dev/$TARGET_DISK" || TARGET_DISK="unknown"
          PAGE=bootloader
          STATUS_MESSAGE="Choose Limine or GRUB."
          render
          printf '\nBootloader [1/2]: '
          IFS= read -r selection </dev/tty
          case "$selection" in
            1) BOOTLOADER="Limine"; BOOT_FS="FAT32";;
            2) BOOTLOADER="GRUB"; BOOT_FS="ext4";;
            *) STATUS_MESSAGE="Invalid bootloader choice."; render; read -r -p "Press Enter to exit..." _ </dev/tty; exit 2;;
          esac
          check_official_runtime
          prepare_partition_plan
          set_stage 4 " OK " "Omarchy 4.6.0 engine found; MBR layout passed safety checks."
          PAGE=username
          STATUS_MESSAGE="Enter a username."
          render
          while true; do
            printf '\nUsername: '
            IFS= read -r USERNAME </dev/tty
            username=$USERNAME
            if [[ $USERNAME =~ $OMARCHY_USERNAME_PATTERN ]] &&
              ! [[ $USERNAME =~ $OMARCHY_RESERVED_USERNAMES ]] &&
              ! omarchy_username_taken "$USERNAME"; then
              break
            fi
            STATUS_MESSAGE="Invalid, reserved or already-used username. Follow Omarchy's username rules."
            render
          done
          PAGE=password
          STATUS_MESSAGE="Enter and confirm the shared password."
          render
          while true; do
            printf '\nPassword: '
            read_secret_stars PASSWORD
            printf 'Confirm password: '
            read_secret_stars PASSWORD_CONFIRM
            printf '\n'
            [[ -n $PASSWORD && $PASSWORD == "$PASSWORD_CONFIRM" ]] && break
            unset PASSWORD PASSWORD_CONFIRM
            STATUS_MESSAGE="Passwords empty or did not match. Try again."
            render
          done
          unset PASSWORD_CONFIRM

          PAGE=keyboard
          KEYBOARD_FILTER=""
          filter_keyboards
          STATUS_MESSAGE="Enter a number, or type S to search."
          render
          while true; do
            printf '\nKeyboard number or S to search (C to cancel): '
            IFS= read -r selection </dev/tty
            case "${selection,,}" in
              s)
                printf 'Filter (e.g. German or English): '
                IFS= read -r KEYBOARD_FILTER </dev/tty
                filter_keyboards
                STATUS_MESSAGE="Choose from the filtered keyboard layouts."
                render
                ;;
              c)
                STATUS_MESSAGE="Keyboard selection cancelled."
                render
                read -r -p "Press Enter to exit..." _ </dev/tty
                exit 2
                ;;
              *)
                if [[ $selection =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#KEYBOARD_MATCH_LABELS[@]} )); then
                  KEYBOARD_LABEL=${KEYBOARD_MATCH_LABELS[selection-1]}
                  KEYBOARD_MAP=${KEYBOARD_MATCH_MAPS[selection-1]}
                  KEYBOARD_INPUT_METHOD=${KEYBOARD_MATCH_INPUT_METHODS[selection-1]}
                  KEYBOARD_XKB_LAYOUT=${KEYBOARD_MATCH_XKB_LAYOUTS[selection-1]}
                  break
                fi
                STATUS_MESSAGE="Invalid keyboard selection. Search or choose a listed number."
                render
                ;;
            esac
          done

          mapfile -t ALL_TIMEZONES < <(timedatectl list-timezones 2>/dev/null)
          (("${#ALL_TIMEZONES[@]}" > 0)) || die "Could not read the system timezone database."
          TIMEZONE_FILTER=""
          filter_timezones
          PAGE=timezone
          STATUS_MESSAGE="Enter a number, or type S to search."
          render
          while true; do
            printf '\nTimezone number or S to search (C to cancel): '
            IFS= read -r selection </dev/tty
            case "${selection,,}" in
              s)
                printf 'Filter (e.g. Europe/ or Tehran): '
                IFS= read -r TIMEZONE_FILTER </dev/tty
                filter_timezones
                STATUS_MESSAGE="Choose from the filtered timezone list."
                render
                ;;
              c)
                STATUS_MESSAGE="Timezone selection cancelled."
                render
                read -r -p "Press Enter to exit..." _ </dev/tty
                exit 2
                ;;
              *)
                if [[ $selection =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#TIMEZONE_MATCHES[@]} )); then
                  TIMEZONE=${TIMEZONE_MATCHES[selection-1]}
                  break
                fi
                STATUS_MESSAGE="Invalid timezone selection. Search or choose a listed number."
                render
                ;;
            esac
          done

          HOSTNAME=$(generate_omarchy_hostname "$USERNAME")
          PAGE=summary
          STATUS_MESSAGE="Confirm only if all details are correct."
          render
          printf '\nConfirm installation? [y/N]: '
          IFS= read -r confirm </dev/tty
          if [[ ${confirm,,} == y || ${confirm,,} == yes ]]; then
            VERIFY_MEDIA=true
            printf '\nVerify the Omarchy root image and offline package mirrors? [Y/n]: '
            IFS= read -r verify_choice </dev/tty
            case "${verify_choice,,}" in
              n|no) VERIFY_MEDIA=false ;;
              *) VERIFY_MEDIA=true ;;
            esac
            if perform_installation; then
              INSTALL_SUCCESS=true
              # The official Omarchy dashboard owns the final reboot prompt.
              exit 0
            else
              install_rc=$?
              FAILURE_REASON="Installation returned a non-zero status without a more specific stop message."
              FAILURE_EXIT_CODE=$install_rc
              FAILURE_STAGE="${STATUS_MESSAGE:-Installation}"
              FAILURE_LOG_TAIL="$(sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g' "$INSTALLER_LOG" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 5 || true)"
              PAGE=error
              STATUS_MESSAGE="Installation failed (exit code $install_rc)."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 1
            fi
          fi
          unset PASSWORD PASSWORD_CONFIRM
          STATUS_MESSAGE="Cancelled. No disks were changed."
          render
          printf '\n\033[?25h'
          read -r -p "Press Enter to exit safely... " _ </dev/tty
          exit 0
        fi
        PAGE=partition
        STATUS_MESSAGE="Invalid selection. No disks were changed."
        render
        printf '\nPress Enter to return to the welcome screen...'
        read -r _ </dev/tty
        PAGE=welcome
        MENU_ACTIVE=true
        STATUS_MESSAGE="Ready. No partitions mounted, formatted, or changed."
        render
        continue
        ;;
      c)
        MENU_ACTIVE=false
        STATUS_MESSAGE="Cancelled by user. No disks were changed."
        render
        exit 0
        ;;
      *)
        STATUS_MESSAGE="Invalid choice. Press P to proceed or C to cancel."
        render
        ;;
    esac
  done
else
  printf '%s\n' "Interactive menu requires a terminal; no disks were changed."
  exit 2
fi

DARK_BG=$'\033[100m'
INSTALL_PROGRESS=0

repeat_char() {
  local char=$1 count=$2
  printf -v REPEAT '%*s' "$count" ''
  REPEAT=${REPEAT// /$char}
  printf '%s' "$REPEAT"
}

# Content width is BOX_W - 4: borders plus one padding space on each side.
# fold wraps long paths and status messages instead of letting them break the frame.
frame_line() {
  local color=$1 value=$2 part wrap_mode=${3:-words}
  while IFS= read -r part; do
    printf '%s%s│%s %s%-*s%s %s│%s\n' \
      "$pad" "$RED" "$RESET" "$color" "$INNER_W" "$part" "$RESET" "$RED" "$RESET"
  done < <(
    if [[ $wrap_mode == hard ]]; then
      printf '%s\n' "$value" | expand -t 8 | fold -w "$INNER_W"
    else
      printf '%s\n' "$value" | fold -s -w "$INNER_W"
    fi
  )
}

frame_rule() {
  printf '%s%s├%s┤%s\n' "$pad" "$RED" "$(repeat_char '─' "$((BOX_W - 2))")" "$RESET"
}

draw_progress_bar() {
  local width=$((INNER_W - 2)) filled
  (( width < 8 )) && width=8
  filled=$((width * INSTALL_PROGRESS / 100))
  (( filled > width )) && filled=$width
  printf '%s%s│%s ' "$pad" "$RED" "$RESET"
  printf '%s' "$YELLOW_BG"
  repeat_char ' ' "$filled"
  printf '%s%s' "$RESET" "$DARK_BG"
  repeat_char ' ' "$((width - filled))"
  printf '%s │%s\n' "$RESET" "$RED"
  printf '%s' "$RESET"
}

set_install_progress() {
  INSTALL_PROGRESS=$1
  STATUS_MESSAGE=$2
  PAGE=progress
  render
}

# Mount the ISO and its live SquashFS in place. Nothing is extracted to disk.
RUNTIME_TMP="/tmp/omarchy-mbr-installer"
ISO_MOUNT="$RUNTIME_TMP/iso"
LIVE_ROOT="$RUNTIME_TMP/live-root"
AIROOTFS=""
for stale_mount in "$ISO_MOUNT" "$LIVE_ROOT" "$INSTALL_WORK_DIR/iso" "$INSTALL_WORK_DIR/host-bash"; do
  findmnt -rn -M "$stale_mount" >/dev/null 2>&1 &&
    die "A mount from an earlier installer run is still present at $stale_mount. It was not touched; inspect it before retrying."
done
mkdir -p "$RUNTIME_TMP" "$ISO_MOUNT" "$LIVE_ROOT" "$INSTALL_WORK_DIR/iso" ||
  die "Could not create temporary ISO mountpoints."
mount -o loop,ro "$ISO" "$ISO_MOUNT" || die "Could not mount the Omarchy 4.6.0 ISO."
ISO_MOUNT_OWNED=true
mount --bind "$ISO_MOUNT" "$INSTALL_WORK_DIR/iso" ||
  die "Could not expose the mounted ISO through the live runtime's /run."
ISO_BIND_OWNED=true
AIROOTFS="$ISO_MOUNT/arch/x86_64/airootfs.sfs"
[[ -s $AIROOTFS ]] || die "Omarchy live filesystem not found at arch/x86_64/airootfs.sfs."
mount -t squashfs -o loop,ro "$AIROOTFS" "$LIVE_ROOT" || die "Could not mount Omarchy's live SquashFS."
LIVE_ROOT_OWNED=true
mkdir -p "$LIVE_ROOT/mnt" "$LIVE_ROOT/var/log" ||
  die "Could not prepare bind-mount locations for the Omarchy runtime."

# Load the exact keyboard labels, console maps and input-method metadata from the mounted 4.6.0 runtime.
OMARCHY_PATH="$LIVE_ROOT/usr/share/omarchy"
# Omarchy 4.6.0's own configurator first checks the ISO-vendored copy,
# then falls back to the runtime package's provisioning path.
SETUP_FORM="$LIVE_ROOT/usr/share/omarchy-iso/setup-form.sh"
if [[ ! -r "$SETUP_FORM" ]]; then
  SETUP_FORM="$LIVE_ROOT/usr/share/omarchy/install/provisioning/setup-form.sh"
fi
if [[ -r "$SETUP_FORM" ]]; then
  # shellcheck disable=SC1091
  source "$SETUP_FORM"
else
  die "Omarchy 4.6.0 setup form is missing from both the ISO-vendored and runtime-package locations."
fi
KEYBOARD_LABELS=()
KEYBOARD_MAPS=()
KEYBOARD_INPUT_METHODS=()
KEYBOARD_XKB_LAYOUTS=()
if [[ -n ${OMARCHY_KEYBOARD_LAYOUTS:-} ]]; then
  while IFS='|' read -r label keymap input_method xkb_layout; do
    [[ -n $label && -n $keymap ]] || continue
    KEYBOARD_LABELS+=("$label")
    KEYBOARD_MAPS+=("$keymap")
    KEYBOARD_INPUT_METHODS+=("${input_method:-none}")
    KEYBOARD_XKB_LAYOUTS+=("$xkb_layout")
  done <<<"$OMARCHY_KEYBOARD_LAYOUTS"
fi
ALL_TIMEZONES=()
TIMEZONE_MATCHES=()
TIMEZONE_FILTER=""
KEYBOARD_MATCH_LABELS=()
KEYBOARD_MATCH_MAPS=()
KEYBOARD_MATCH_INPUT_METHODS=()
KEYBOARD_MATCH_XKB_LAYOUTS=()
KEYBOARD_FILTER=""
KEYBOARD_INPUT_METHOD="none"
KEYBOARD_XKB_LAYOUT=""

filter_timezones() {
  local zone
  TIMEZONE_MATCHES=()
  for zone in "${ALL_TIMEZONES[@]}"; do
    if [[ -z $TIMEZONE_FILTER || ${zone,,} == *${TIMEZONE_FILTER,,}* ]]; then
      TIMEZONE_MATCHES+=("$zone")
    fi
  done
  (("${#TIMEZONE_MATCHES[@]}" > 0)) || TIMEZONE_MATCHES=()
}

filter_keyboards() {
  local i label
  KEYBOARD_MATCH_LABELS=()
  KEYBOARD_MATCH_MAPS=()
  KEYBOARD_MATCH_INPUT_METHODS=()
  KEYBOARD_MATCH_XKB_LAYOUTS=()
  for i in "${!KEYBOARD_LABELS[@]}"; do
    label=${KEYBOARD_LABELS[i]}
    if [[ -z $KEYBOARD_FILTER || ${label,,} == *${KEYBOARD_FILTER,,}* ]]; then
      KEYBOARD_MATCH_LABELS+=("$label")
      KEYBOARD_MATCH_MAPS+=("${KEYBOARD_MAPS[i]}")
      KEYBOARD_MATCH_INPUT_METHODS+=("${KEYBOARD_INPUT_METHODS[i]}")
      KEYBOARD_MATCH_XKB_LAYOUTS+=("${KEYBOARD_XKB_LAYOUTS[i]}")
    fi
  done
}

# Read a secret without echoing it; display only one asterisk per character.
read_secret_stars() {
  local destination=$1 char
  local value=""
  while IFS= read -r -s -n1 char </dev/tty; do
    [[ -z $char ]] && break
    case "$char" in
      $'\177'|$'\b')
        if (("${#value}" > 0)); then
          value=${value%?}
          printf '\b \b' >/dev/tty
        fi
        ;;
      *)
        value+=$char
        printf '*' >/dev/tty
        ;;
    esac
  done
  printf -v "$destination" '%s' "$value"
  printf '\n' >/dev/tty
}

# Omarchy 4.6.0 hostname convention: username + normalized DMI maker/model.
generate_omarchy_hostname() {
  local user=${1:0:30} vendor="" model="" maker="" first=""
  local IFS=' '
  if declare -F omarchy_generate_hostname >/dev/null 2>&1; then
    username=$user
    omarchy_generate_hostname
    printf '%s\n' "$hostname"
    return 0
  fi
  local -a words=()
  if [[ -r /sys/class/dmi/id/sys_vendor ]]; then
    vendor=$(</sys/class/dmi/id/sys_vendor)
    if [[ ${vendor,,} == lenovo ]]; then
      model=$(cat /sys/class/dmi/id/product_version 2>/dev/null || true)
    else
      model=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
    fi
  fi
  case "${vendor,,} ${model,,}" in
    *qemu*|*virtualbox*|*vmware*|*"virtual machine"*|*kvm*|*parallels*|*bochs*|*"xen "*)
      maker=vm; model=""
      ;;
    *)
      case "${vendor,,}" in *"to be filled"*|*"system manufacturer"*|*"default string"*|*"not applicable"*) vendor="" ;; esac
      case "${model,,}" in *"to be filled"*|*"system product name"*|*"default string"*|*"not applicable"*) model="" ;; esac
      first=$(printf '%s' "${vendor%% *}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
      case "$first" in asustek) maker=asus ;; micro-star) maker=msi ;; hewlett-packard) maker=hp ;; *) maker=$first ;; esac
      model=$(sed -E 's/\([^)]*\)//g' <<<"$model" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/ /g')
      read -r -a words <<<"$model"
      if [[ ${words[0]:-} == "$maker" || ${words[0]:-} == "$first" ]]; then words=("${words[@]:1}"); fi
      model="${words[0]:-}${words[1]:-}"
      maker=${maker:0:12}; model=${model:0:16}
      ;;
  esac
  [[ -n $maker$model ]] || maker=omarchy
  printf '%s %s%s\n' "$user" "$maker" "$model" |
    tr '[:upper:]' '[:lower:]' |
    sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' |
    cut -c1-63
}

# All temporary credentials/configuration live on the live system's /run tmpfs.
INSTALL_WORK_DIR="/run/omarchy-mbr-installer"
BACKUP_DIR="/var/log/omarchy-mbr-installer"
INSTALL_SUCCESS=false
TARGET_MOUNT_OWNED=false
ROOT_MAPPER_OWNED=false
INSTALL_CONFIG="$INSTALL_WORK_DIR/user_configuration.json"
INSTALL_CREDS="$INSTALL_WORK_DIR/user_credentials.json"
INSTALL_RUNNER="$INSTALL_WORK_DIR/run_official_installer.py"
INSTALL_LOG="/var/log/omarchy-install.log"
INSTALL_STATE="/run/omarchy-install/state.json"
# Keep the host live-session /mnt (including USB2) completely untouched.
# The prepared target is bind-mounted as /mnt only inside the Omarchy chroot.
TARGET_MOUNT="$INSTALL_WORK_DIR/target"
ROOT_MAPPER="/dev/mapper/omarchy_root"
BOOT_SIZE_BYTES=$((2 * 1024 * 1024 * 1024))
BOOT_SIZE_LABEL="2 GiB"
ROOT_SIZE_LABEL="unknown"
BOOT_PARTITION=""
BOOT_PART_NUM=""
ROOT_END=""
BOOT_START=""
BOOT_END=""
TARGET_START=""
TARGET_END=""
TARGET_PART_NUM=""
TARGET_SECTOR_SIZE=""
BOOT_PART_KIND=""
MBR_BACKUP_SECTORS=1
SCRIPT_SOURCE_DISK=""
LIVE_SOURCE_DISK=""
PASSWORD_HASH=""

disk_for_source() {
  local source=$1 type parent backing
  source=${source%%\[*}
  [[ -b $source ]] || return 1
  type=$(lsblk -dnro TYPE "$source" 2>/dev/null | head -n1)
  case "$type" in
    disk) printf '%s\n' "$source"; return 0 ;;
    part)
      parent=$(lsblk -dnro PKNAME "$source" 2>/dev/null | head -n1)
      [[ -n $parent ]] && printf '/dev/%s\n' "$parent"
      return 0
      ;;
    loop)
      backing=$(losetup -n -O BACK-FILE "$source" 2>/dev/null | head -n1)
      [[ -n $backing ]] || return 1
      source=$(findmnt -no SOURCE -T "$backing" 2>/dev/null | head -n1)
      [[ -b $source ]] || return 1
      type=$(lsblk -dnro TYPE "$source" 2>/dev/null | head -n1)
      if [[ $type == part ]]; then
        parent=$(lsblk -dnro PKNAME "$source" 2>/dev/null | head -n1)
        [[ -n $parent ]] && printf '/dev/%s\n' "$parent"
      elif [[ $type == disk ]]; then
        printf '%s\n' "$source"
      else
        return 1
      fi
      return 0
      ;;
  esac
  return 1
}

check_official_runtime() {
  local version runtime_package="omarchy"
  for cmd in lsblk findmnt sfdisk blkid timedatectl awk sed grep head wc find dd \
    parted partprobe blockdev wipefs mkfs.fat mkfs.ext4 cryptsetup btrfs mount umount \
    udevadm jq openssl arch-chroot pacman python3 losetup swapon sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required installation command missing: $cmd"
  done
  [[ -x $LIVE_ROOT/usr/local/bin/omarchy-iso-install ]] || die "Omarchy 4.6.0 installer runtime is missing from the mounted SquashFS."
  [[ -x $LIVE_ROOT/usr/local/bin/omarchy-luks-calibrate ]] || die "Omarchy's LUKS calibration helper is missing."
  [[ -x $LIVE_ROOT/usr/local/bin/omarchy-release-install-target ]] || die "Omarchy 4.6.0 install-target release helper is missing from the mounted SquashFS."
  [[ -r "$SETUP_FORM" ]] || die "Omarchy 4.6.0 setup form is missing from both supported locations in the mounted SquashFS."
  [[ -r $LIVE_ROOT/usr/share/omarchy-iso/orchestrator/phases_impl.py ]] || die "Omarchy 4.6.0 installation engine is missing."
  [[ -s $ISO_MOUNT/arch/x86_64/omarchy-root.sfs && -s $ISO_MOUNT/arch/x86_64/omarchy-root.sfs.sha256 ]] ||
    die "Omarchy's root image or its checksum is missing from the mounted ISO."
  [[ -d $LIVE_ROOT/var/cache/omarchy/mirror/offline ]] ||
    die "Omarchy's offline package mirror directory is missing from the mounted live SquashFS: $LIVE_ROOT/var/cache/omarchy/mirror/offline"
  [[ -s $LIVE_ROOT/usr/share/omarchy-iso/offline-mirror.sha256 ]] ||
    die "Omarchy's offline package-mirror checksum list is missing from the mounted live SquashFS."

  if [[ -r $LIVE_ROOT/usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source "$LIVE_ROOT/usr/share/omarchy-iso/package-targets" || die "Could not load Omarchy's package-target definitions."
    runtime_package=${OMARCHY_RUNTIME_PACKAGE:-$runtime_package}
  fi
  # The live airootfs is an ArchISO runtime, not the installed Omarchy
  # root image. Its pacman database is not a reliable source for the Omarchy
  # release version, so do not reject this supplied 4.6.0 ISO based on it.
  # SETUP_FORM was validated before loading package-targets; do not re-check a sourced variable here.
  printf 'Omarchy 4.6.0 ISO runtime assets are present; live airootfs package version is not used.\n'
  [[ $(uname -m) == "x86_64" ]] || die "This MBR installer currently supports x86_64 only."

  SCRIPT_SOURCE_DISK=$(disk_for_source "$(findmnt -no SOURCE -T "$SCRIPT_DIR" 2>/dev/null | head -n1)" || true)
  LIVE_SOURCE_DISK=$(disk_for_source "$(findmnt -no SOURCE "$ISO_MOUNT" 2>/dev/null | head -n1)" || true)
}
prepare_partition_plan() {
  local pttype rm tran table target_line primary_count max_logical n
  local alignment_sectors boot_sectors root_sectors root_bytes overlap
  local first_partition_start existing_boot existing_boot_start existing_boot_end existing_boot_type existing_boot_fs existing_boot_dev extended_line logical_target extended_part_num extended_start extended_end

  [[ $TARGET_DISK != "unknown" && -b $TARGET_DISK ]] || die "Could not identify the parent disk for $TARGET_PARTITION."
  [[ $(lsblk -dnro TYPE "$TARGET_PARTITION" 2>/dev/null) == "part" ]] || die "The selected target is not a normal disk partition."
  pttype=$(lsblk -dnro PTTYPE "$TARGET_DISK" 2>/dev/null | head -n1)
  [[ $pttype == "dos" || $pttype == "msdos" ]] || die "The target disk must use an MBR/DOS partition table; detected: ${pttype:-unknown}."

  IFS=' ' read -r rm tran < <(lsblk -dnro RM,TRAN "$TARGET_DISK" 2>/dev/null)
  [[ $rm != "1" && $tran != "usb" ]] || die "The selected target is on a removable/USB disk. Choose the internal installation disk instead."
  [[ $TARGET_DISK != "$SCRIPT_SOURCE_DISK" ]] || die "The selected target contains installer.sh. The installer USB is protected."
  [[ $TARGET_DISK != "$LIVE_SOURCE_DISK" ]] || die "The selected target is the currently booted Omarchy installation medium."

  mkdir -p "$TARGET_MOUNT" || die "Could not prepare $TARGET_MOUNT."
  if findmnt -rn -M "$TARGET_MOUNT" >/dev/null 2>&1; then
    die "$TARGET_MOUNT is already a mountpoint. Unmount it before installing."
  fi
  [[ -z $(find "$TARGET_MOUNT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] ||
    die "$TARGET_MOUNT is not empty. Clear it before installing."
  [[ ! -e $ROOT_MAPPER ]] || die "$ROOT_MAPPER already exists. Close or inspect that mapping before installing."

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] ||
    die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK") || die "Could not read the disk's logical sector size."
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))

  # Stale signatures (including LUKS headers from a failed attempt) are not
  # a blocker. The selected, unmounted partition is wiped and reformatted
  # after the user confirms the installation.
  printf 'Existing signatures on %s will be erased during installation.\n' "$TARGET_PARTITION"
  existing_boot=$(awk -F: -v n="$TARGET_PART_NUM" -v e="$TARGET_END" -v b="$boot_sectors" -v a="$alignment_sectors" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      s=$2; z=$3; sub(/s$/, "", s); sub(/s$/, "", z);
      if (s == e+1 && (z-s+1) >= b-a && (z-s+1) <= b+a) { found=$1; count++ }
    }
    END { if (count == 1) print found; else if (count > 1) exit 4 }
  ' <<<"$table") || die "More than one partition could be mistaken for the existing /boot partition."
  REUSE_BOOT_PARTITION=false
  if [[ -n $existing_boot ]]; then
    if [[ $TARGET_DISK =~ [0-9]$ ]]; then existing_boot_dev="${TARGET_DISK}p${existing_boot}"; else existing_boot_dev="${TARGET_DISK}${existing_boot}"; fi
    existing_boot_start=$(awk -F: -v n="$existing_boot" '$1 == n {v=$2; sub(/s$/, "", v); print v}' <<<"$table")
    existing_boot_end=$(awk -F: -v n="$existing_boot" '$1 == n {v=$3; sub(/s$/, "", v); print v}' <<<"$table")
    existing_boot_type=$(lsblk -dnro PARTTYPE "$existing_boot_dev" 2>/dev/null | tr '[:upper:]' '[:lower:]')
    # lsblk versions may report DOS partition types as "c", "0xc", or
    # "0x0c". Normalize these equivalent representations before comparing.
    existing_boot_type=${existing_boot_type#0x}
    existing_boot_type=${existing_boot_type#0}
    existing_boot_fs=$(blkid -s TYPE -o value "$existing_boot_dev" 2>/dev/null || true)
    existing_boot_label=$(blkid -s LABEL -o value "$existing_boot_dev" 2>/dev/null || true)
    if [[ $BOOT_FS == "FAT32" ]]; then
      # FAT32 MBR partitions may use either the CHS (0x0b) or LBA (0x0c)
      # partition type. The filesystem and OMARCHYBOOT label identify the
      # intended partition; do not reject it solely for using 0x0b.
      if [[ ! ( $existing_boot_type == "b" || $existing_boot_type == "c" ) ||
            $existing_boot_fs != "vfat" || $existing_boot_label != "OMARCHYBOOT" ]]; then
        die "Adjacent 2 GiB partition $existing_boot_dev is not the expected OMARCHYBOOT FAT32 partition (MBR type=$existing_boot_type, filesystem=$existing_boot_fs, label=$existing_boot_label)."
      fi
    else
      [[ $existing_boot_type == "0x83" && ( $existing_boot_fs == "ext4" || -z $existing_boot_fs ) ]] ||
        die "A 2 GiB partition follows the selected root, but it is not a verified ext4/MBR /boot partition for GRUB. Refusing to overwrite it."
    fi
    ! findmnt -rn -S "$existing_boot_dev" >/dev/null 2>&1 || die "The detected existing /boot partition $existing_boot_dev is mounted."
    [[ -z $(lsblk -nrpo MOUNTPOINT "$existing_boot_dev" 2>/dev/null | awk 'NF {print; exit}') ]] || die "The detected existing /boot partition $existing_boot_dev or a child is mounted."
    [[ $(lsblk -nrpo NAME "$existing_boot_dev" 2>/dev/null | wc -l) -eq 1 ]] || die "The detected existing /boot partition $existing_boot_dev has child devices; refusing to reuse it."
    ! swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$existing_boot_dev" || die "The detected existing /boot partition $existing_boot_dev is active swap."
    BOOT_PART_NUM=$existing_boot
    BOOT_PARTITION=$existing_boot_dev
    BOOT_START=$existing_boot_start
    BOOT_END=$existing_boot_end
    ROOT_END=$TARGET_END
    REUSE_BOOT_PARTITION=true
    BOOT_PART_KIND=$([[ $existing_boot -ge 5 ]] && printf logical || printf primary)
    printf 'Detected matching existing /boot partition %s; it will be reused and reformatted.\n' "$BOOT_PARTITION"
  fi

  first_partition_start=$(awk -F: '$1 ~ /^[0-9]+$/ {a=$2; sub(/s$/, "", a); if (min == "" || a < min) min=a} END {print min+0}' <<<"$table")
  (( first_partition_start > 0 )) || die "Could not determine the first partition boundary for MBR backup."
  MBR_BACKUP_SECTORS=$((first_partition_start * TARGET_SECTOR_SIZE / 512))
  (( MBR_BACKUP_SECTORS >= 1 )) || MBR_BACKUP_SECTORS=1
  (( MBR_BACKUP_SECTORS <= 16384 )) || MBR_BACKUP_SECTORS=16384

  if [[ ${REUSE_BOOT_PARTITION:-false} != true ]]; then
    BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
    BOOT_START=$((BOOT_END - boot_sectors + 1))
    ROOT_END=$((BOOT_START - 1))
  fi
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  logical_target=0
  extended_part_num=""
  if (( TARGET_PART_NUM >= 5 )); then
    logical_target=1
    # Parted -m omits the MBR primary/logical/extended type column.
    # Read the DOS extended type from lsblk, then use its partition number
    # to retrieve the exact sector boundaries from Parted.
    extended_part_num=$(lsblk -nrpo PARTN,PARTTYPE "$TARGET_DISK" 2>/dev/null |
      awk 'tolower($2) ~ /^0x0?5$/ || tolower($2) ~ /^0x0?f$/ || tolower($2) == "0x85" {print $1}')
    [[ $extended_part_num =~ ^[0-9]+$ ]] ||
      die "Could not identify exactly one MBR extended partition for the selected logical partition."
    extended_line=$(awk -F: -v n="$extended_part_num" '$1 == n {print $2 ":" $3}' <<<"$table")
    [[ -n $extended_line ]] ||
      die "The MBR extended partition is missing from Parted's partition table."
    IFS=: read -r extended_start extended_end <<<"$extended_line"
    extended_start=${extended_start%s}
    extended_end=${extended_end%s}
    [[ $extended_start =~ ^[0-9]+$ && $extended_end =~ ^[0-9]+$ ]] ||
      die "Could not read the extended partition's sector boundaries."
    (( extended_start <= TARGET_START && extended_end >= TARGET_END )) ||
      die "The extended partition does not contain the entire selected logical partition. The installer will not resize the extended partition or touch another partition."
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      (( existing_boot == TARGET_PART_NUM + 1 )) || die "The detected /boot is not the next logical partition after the selected root."
      max_logical=$(awk -F: '$1 ~ /^[0-9]+$/ && $1 >= 5 {if ($1 > max) max=$1} END {print max+0}' <<<"$table")
      (( max_logical == existing_boot && extended_start <= existing_boot_start && extended_end >= existing_boot_end )) ||
        die "The detected logical /boot is not the final logical partition fully contained by the extended partition."
    fi
  else
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      (( existing_boot >= 1 && existing_boot <= 4 )) || die "The detected /boot is not an MBR primary partition alongside the selected primary root."
    fi
  fi

  if [[ ${REUSE_BOOT_PARTITION:-false} != true ]]; then
  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" -v logical="$logical_target" -v extended="$extended_part_num" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (!(logical && $1 == extended) && a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."
  fi

  if [[ ${REUSE_BOOT_PARTITION:-false} != true ]]; then
  if (( TARGET_PART_NUM >= 5 )); then
    BOOT_PART_KIND="logical"
    max_logical=$(awk -F: '$1 ~ /^[0-9]+$/ && $1 >= 5 {if ($1 > max) max=$1} END {print max+0}' <<<"$table")
    (( max_logical == TARGET_PART_NUM )) ||
      die "The selected MBR logical partition is not the last logical partition. Creating /boot here could renumber existing partitions, so the installer will not proceed."
    BOOT_PART_NUM=$((max_logical + 1))
  else
    BOOT_PART_KIND="primary"
    primary_count=$(awk -F: '$1 ~ /^[1-4]$/ {n++} END {print n+0}' <<<"$table")
    (( primary_count < 4 )) ||
      die "All four MBR primary partition entries are occupied. A separate /boot partition cannot be added safely."
    for n in 1 2 3 4; do
      if ! awk -F: -v n="$n" '$1 == n {found=1} END {exit !found}' <<<"$table"; then
        BOOT_PART_NUM=$n
        break
      fi
    done
  fi
  [[ ${REUSE_BOOT_PARTITION:-false} == true || -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."
  fi
  if [[ ${REUSE_BOOT_PARTITION:-false} != true ]]; then
    if [[ $TARGET_DISK =~ [0-9]$ ]]; then
      BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
    else
      BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
    fi
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}
verify_install_media() {
  set_install_progress 7 "Verifying the Omarchy 4.6.0 root image and offline package mirrors..."
  mkdir -p "$INSTALL_WORK_DIR" /var/log || die "Could not create the temporary installer directory."
  chmod 700 "$INSTALL_WORK_DIR" || die "Could not secure the temporary installer directory."
  local image_dir="$ISO_MOUNT/arch/x86_64"
  local mirror_dir="$LIVE_ROOT/var/cache/omarchy/mirror/offline"
  local mirror_sums="$LIVE_ROOT/usr/share/omarchy-iso/offline-mirror.sha256"
  [[ -s "$image_dir/omarchy-root.sfs.sha256" ]] || die "Omarchy root-image checksum is missing."
  (cd "$image_dir" && sha256sum -c omarchy-root.sfs.sha256) >>"$INSTALL_LOG" 2>&1 ||
    die "Omarchy root-image checksum failed. No target partitions have been changed."
  [[ -s $mirror_sums && -d $mirror_dir ]] || die "Omarchy's offline package mirror or checksum list is missing."
  (cd "$mirror_dir" && sha256sum -c "$mirror_sums") >>"$INSTALL_LOG" 2>&1 ||
    die "Omarchy offline package-mirror verification failed. No target partitions have been changed."
  set_install_progress 10 "Root image and offline package mirrors verified."
}
restore_partition_table_backup() {
  local disk=$1 backup=$2 log_file=$3
  sfdisk --force "$disk" <"$backup" >>"$log_file" 2>&1 || return 1
  partprobe "$disk" >>"$log_file" 2>&1 || true
  udevadm settle >>"$log_file" 2>&1 || true
}

create_partition_layout() {
  local backup="$BACKUP_DIR/partition-table.before"
  local mbr_backup="$BACKUP_DIR/mbr.before"
  local plan="$INSTALL_WORK_DIR/partition-table.planned"
  local actual_table actual_root actual_boot actual_root_start actual_root_size actual_boot_start actual_boot_size
  local boot_type
  mkdir -p "$BACKUP_DIR" || die "Could not create the persistent disk-backup directory."
  chmod 700 "$BACKUP_DIR" || die "Could not secure the disk-backup directory."
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$mbr_backup" bs=512 count="$MBR_BACKUP_SECTORS" status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the original MBR boot code and embedding area."

  if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
    set_install_progress 16 "Verified existing /boot partition; preserving partition boundaries..."
    [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] || die "The selected root or detected /boot device node is missing."
    printf 'Reusing existing /boot %s; no partition-table changes will be made.\n' "$BOOT_PARTITION" | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
    return 0
  fi
  set_install_progress 12 "Preparing a complete MBR partition-table update..."
  if [[ $BOOT_FS == "FAT32" ]]; then boot_type="0c"; else boot_type="83"; fi
  if ! awk -v target="$TARGET_PARTITION" -v newpart="$BOOT_PARTITION" \
      -v root_size="$((ROOT_END - TARGET_START + 1))" \
      -v boot_start="$BOOT_START" -v boot_size="$((BOOT_END - BOOT_START + 1))" \
      -v boot_type="$boot_type" '
    {
      line=$0
      if (index(line, target " :") == 1) {
        # sfdisk may pad the value after "=" with spaces. Accept optional
        # whitespace around "=" and require exactly one target partition row.
        if (found != 0) exit 4
        if (sub(/size[[:space:]]*=[[:space:]]*[0-9]+/, "size=" root_size, line) != 1) exit 4
        found++
      }
      print line
    }
    END {
      if (found != 1) exit 5
      printf "%s : start=%s, size=%s, type=%s\n", newpart, boot_start, boot_size, boot_type
    }
  ' "$backup" >"$plan"; then
    die "Could not construct an unambiguous MBR partition-table plan. No disk changes have been made."
  fi
  if ! sfdisk --no-act "$TARGET_DISK" <"$plan" >>"$INSTALL_LOG" 2>&1; then
    tail -n 40 "$INSTALL_LOG" >>"$INSTALLER_LOG" 2>/dev/null || true
    die "The proposed MBR partition-table update failed validation. No partition changes were applied."
  fi

  STATUS_MESSAGE="Updating only the selected partition boundary and adding /boot..."
  render
  if ! sfdisk --no-reread "$TARGET_DISK" <"$plan" >>"$INSTALL_LOG" 2>&1; then
    tail -n 40 "$INSTALL_LOG" >>"$INSTALLER_LOG" 2>/dev/null || true
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "Could not safely apply the planned MBR partition-table update. No filesystem has been formatted; the original partition-table backup is at $backup."
  fi
  if ! partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1; then
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "The kernel could not reload the updated partition table. The original partition-table backup is at $backup."
  fi
  if ! udevadm settle >>"$INSTALL_LOG" 2>&1; then
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "udevadm could not settle after the partition-table update. The original partition-table backup is at $backup."
  fi
  actual_table=$(sfdisk --dump "$TARGET_DISK" 2>>"$INSTALL_LOG") || {
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "Could not verify the updated MBR partition table. The original backup is at $backup."
  }
  actual_root=$(grep -F "$TARGET_PARTITION :" <<<"$actual_table" || true)
  actual_boot=$(grep -F "$BOOT_PARTITION :" <<<"$actual_table" || true)
  actual_root_start=$(sed -nE 's/.*start=([0-9]+).*/\1/p' <<<"$actual_root")
  actual_root_size=$(sed -nE 's/.*size=([0-9]+).*/\1/p' <<<"$actual_root")
  actual_boot_start=$(sed -nE 's/.*start=([0-9]+).*/\1/p' <<<"$actual_boot")
  actual_boot_size=$(sed -nE 's/.*size=([0-9]+).*/\1/p' <<<"$actual_boot")
  if [[ $actual_root_start != "$TARGET_START" ||
        $actual_root_size != "$((ROOT_END - TARGET_START + 1))" ||
        $actual_boot_start != "$BOOT_START" ||
        $actual_boot_size != "$((BOOT_END - BOOT_START + 1))" ]]; then
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "The written MBR boundaries do not match the verified plan. The original partition-table backup is at $backup."
  fi
  if [[ ! -b $TARGET_PARTITION || ! -b $BOOT_PARTITION ]]; then
    restore_partition_table_backup "$TARGET_DISK" "$backup" "$INSTALL_LOG" || true
    die "The new partition device nodes did not appear. The original partition-table backup is at $backup; reboot the live USB before retrying."
  fi
  set_install_progress 16 "Partition boundaries verified. Preparing the filesystems..."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  set_install_progress 18 "Formatting /boot and creating the encrypted root..."
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not clear the selected partition signatures. Reboot before retrying."
  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHYBOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not format the new FAT32 /boot partition."
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not format the new ext4 /boot partition."
  fi
  # Mirror the helper's real diagnostic to the USB log as well. Previously
  # its output went only to /var/log/omarchy-install.log, hiding the cause.
  local luks_log="$INSTALL_WORK_DIR/luks-format.log" luks_rc=0
  # Run Omarchy 4.6.0's exact calibration module with the live host's
  # Python instead of chroot-executing its thin /usr/local/bin wrapper.
  # The wrapper can be present (-x) yet fail under chroot if its interpreter
  # cannot be resolved there; the module itself is pure Python + host tools.
  local luks_module="$LIVE_ROOT/usr/share/omarchy-iso/orchestrator/luks_calibration.py"
  [[ -r "$luks_module" ]] || die "Omarchy's LUKS calibration module is missing: $luks_module"
  if printf '%s' "$PASSWORD" | python3 "$luks_module" format "$TARGET_PARTITION" >"$luks_log" 2>&1; then
    tee -a "$INSTALL_LOG" "$INSTALLER_LOG" <"$luks_log" >/dev/null
  else
    luks_rc=$?
    tee -a "$INSTALL_LOG" "$INSTALLER_LOG" <"$luks_log" >/dev/null
    printf 'LUKS helper exit status: %s; target: %s\n' "$luks_rc" "$TARGET_PARTITION" | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
    die "Omarchy's LUKS2 formatting helper failed. Exact helper output is recorded above; do not retry until the target partition is inspected."
  fi
  if ! printf '%s' "$PASSWORD" | cryptsetup open --key-file=- --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1; then
    die "Could not open the new LUKS2 container with the installation password."
  fi
  ROOT_MAPPER_OWNED=true
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG") ||
    die "Could not read the new LUKS UUID."
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."
  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not create Btrfs inside the LUKS2 container."
  mkdir -p "$top" || die "Could not create the temporary Btrfs mountpoint."
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the new Btrfs filesystem."
  BTRFS_TOP_OWNED=true
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1 || die "Could not create the @ subvolume."
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1 || die "Could not create the @home subvolume."
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1 || die "Could not create the @log subvolume."
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1 || die "Could not create the @pkg subvolume."
  umount "$top" >>"$INSTALL_LOG" 2>&1 || die "Could not unmount the Btrfs top-level mount."
  BTRFS_TOP_OWNED=false
  mkdir -p "$TARGET_MOUNT" || die "Could not create the target mountpoint."
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @ root subvolume."
  TARGET_MOUNT_OWNED=true
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot" ||
    die "Could not create Omarchy's target mount directories."
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @home subvolume."
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @log subvolume."
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @pkg subvolume."
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not mount the FAT32 /boot partition."
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not mount the ext4 /boot partition."
  fi
  set_install_progress 30 "Encrypted Btrfs root and /boot are mounted. Preparing Omarchy..."
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r $LIVE_ROOT/usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source "$LIVE_ROOT/usr/share/omarchy-iso/package-targets" || die "Could not load Omarchy's package-target definitions."
    runtime_package=${OMARCHY_RUNTIME_PACKAGE:-$runtime_package}
    settings_package=${OMARCHY_SETTINGS_PACKAGE:-$settings_package}
  fi

  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  jq -n \
    --arg username "$USERNAME" \
    --arg password "$PASSWORD" \
    --arg password_hash "$PASSWORD_HASH" \
    --arg hostname "$HOSTNAME" \
    --arg timezone "$TIMEZONE" \
    --arg keyboard "$KEYBOARD_MAP" \
    --arg input_method "${KEYBOARD_INPUT_METHOD:-none}" \
    --arg xkb_layout "${KEYBOARD_XKB_LAYOUT:-}" \
    --arg boot "$BOOT_PARTITION" \
    --arg root "$TARGET_PARTITION" \
    --arg luks_uuid "$LUKS_UUID" \
    --arg runtime "$runtime_package" \
    --arg settings "$settings_package" \
    '{
      "app_config": null,
      "archinstall-language": "English",
      "auth_config": {},
      "audio_config": {"audio":"pipewire"},
      "bootloader_config": {"bootloader":"Limine","uki":false,"removable":false},
      "custom_commands": [],
      "omarchy_install": {
        "input_method": $input_method,
        "input_xkb_layout": $xkb_layout,
        "language": "en",
        "mode": "protected",
        "target_mount": "/mnt",
        "boot": {
          "loader": "limine",
          "esp_mount": "/boot",
          "esp_path": "/EFI/limine",
          "efi_binary": "limine_x64.efi",
          "enable_fallback": true
        },
        "storage": {
          "esp_device": $boot,
          "root_device": $root,
          "root_mapper": "/dev/mapper/omarchy_root",
          "luks_uuid": $luks_uuid,
          "kernel": "linux-omarchy"
        }
      },
      "disk_config": {"config_type":"pre_mounted_config","mountpoint":"/mnt"},
      "hostname": $hostname,
      "kernels": ["linux-omarchy"],
      "network_config": {"type":"iso"},
      "ntp": true,
      "parallel_downloads": 8,
      "script": null,
      "services": [],
      "swap": true,
      "timezone": $timezone,
      "locale_config": {
        "kb_layout": $keyboard,
        "sys_enc": "UTF-8",
        "sys_lang": "en_US.UTF-8"
      },
      "mirror_config": {
        "custom_repositories": [],
        "custom_servers": [
          {"url":"https://mirror.omarchy.org/$repo/os/$arch"},
          {"url":"https://mirror.rackspace.com/archlinux/$repo/os/$arch"},
          {"url":"https://geo.mirror.pkgbuild.com/$repo/os/$arch"}
        ],
        "mirror_regions": {},
        "optional_repositories": []
      },
      "packages": ["base-devel","git","omarchy-keyring",$settings,$runtime],
      "profile_config": {"gfx_driver":null,"greeter":null,"profile":{}},
      "version": "3.0.9"
    }' >"$INSTALL_CONFIG" || die "Could not create the Omarchy installation configuration."

  jq -n \
    --arg username "$USERNAME" \
    --arg password "$PASSWORD" \
    --arg password_hash "$PASSWORD_HASH" \
    '{
      "encryption_password": $password,
      "root_enc_password": $password_hash,
      "users": [{
        "enc_password": $password_hash,
        "groups": [],
        "sudo": true,
        "username": $username
      }]
    }' >"$INSTALL_CREDS" || die "Could not create the Omarchy credentials file."
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS" || die "Could not secure the Omarchy configuration and credentials."
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY' || die "Could not write the temporary Omarchy installation runner."
import os
import sys
import subprocess
import shutil
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

# The ISO is mounted, not extracted. Point the official engine at its root image.
media = Path("/run/omarchy-mbr-installer/iso")
phases.ROOT_IMAGE_DIR = media / "arch" / "x86_64"
phases.ROOT_IMAGE = phases.ROOT_IMAGE_DIR / "omarchy-root.sfs"
phases.BOOT_MEDIUM_MOUNT = media

# Arch Live is the host, not Omarchy's systemd live session. Preserve the
# official pre-format verification gate with direct checks of the exact files.
def verify_mounted_media(ctx):
    image = phases.ROOT_IMAGE
    subprocess.run(["sha256sum", "-c", image.name + ".sha256"],
                   cwd=str(image.parent), check=True)
    sums = phases.MIRROR_SUMS
    mirror = phases.OFFLINE_MIRROR
    subprocess.run(["sha256sum", "-c", str(sums)],
                   cwd=str(mirror), check=True)
phases.verify_install_medium = verify_mounted_media

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if bootloader == "GRUB":
        return
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=Path(boot_device)))

phases._install_pre_mounted_limine = install_pre_mounted_limine

if bootloader == "GRUB":
    original_write_fstab = phases._write_pre_mounted_fstab
    original_validate_fstab = phases._validate_pre_mounted_filesystems

    def write_ext4_fstab(ctx):
        original_write_fstab(ctx)
        fstab = ctx.target / "etc/fstab"
        lines = []
        for line in fstab.read_text().splitlines():
            fields = line.split()
            if len(fields) >= 6 and fields[1] == "/boot":
                fields[2] = "ext4"
                fields[3] = "defaults"
                fields[5] = "2"
                line = "\t".join(fields)
            lines.append(line)
        fstab.write_text("\n".join(lines) + "\n")

    def validate_ext4_fstab(ctx):
        fstab = ctx.target / "etc/fstab"
        original_text = fstab.read_text()
        temporary_lines = []
        for line in original_text.splitlines():
            fields = line.split()
            if len(fields) >= 6 and fields[1] == "/boot":
                fields[2] = "vfat"
                fields[3] = "umask=0077"
                fields[5] = "2"
                line = "\t".join(fields)
            temporary_lines.append(line)
        fstab.write_text("\n".join(temporary_lines) + "\n")
        try:
            original_validate_fstab(ctx)
        finally:
            fstab.write_text(original_text)
        result = subprocess.run(
            ["findmnt", "-n", "-o", "FSTYPE", str(ctx.target / "boot")],
            capture_output=True, text=True, check=True,
        )
        if result.stdout.strip() != "ext4":
            raise RuntimeError(f"GRUB /boot must be ext4, found {result.stdout.strip()!r}")

    phases._write_pre_mounted_fstab = write_ext4_fstab
    phases._validate_pre_mounted_filesystems = validate_ext4_fstab

    original_finalize_limine = phases.finalize_limine_boot

    def finalize_limine_for_grub(ctx):
        real_run = subprocess.run

        def run_without_limine_mbr(*run_args, **run_kwargs):
            command = run_args[0] if run_args else run_kwargs.get("args")
            if (
                isinstance(command, (list, tuple))
                and len(command) >= 3
                and command[0] == "arch-chroot"
                and command[1] == str(ctx.target)
                and command[2] == "limine-install"
            ):
                print("Skipping Limine MBR installation because GRUB was selected.")
                return subprocess.CompletedProcess(command, 0)
            return real_run(*run_args, **run_kwargs)

        subprocess.run = run_without_limine_mbr
        try:
            return original_finalize_limine(ctx)
        finally:
            subprocess.run = real_run

    phases.finalize_limine_boot = finalize_limine_for_grub

# Omarchy 4.6.0 queues Xbox-controller packages for the final hardware-package flush.
# They are optional; if either half of the signed prebuilt pair is absent from
# this ISO's configured sync repositories, don't let that optional feature abort
# the whole system configuration. Keep the official helper and all other queued
# packages unchanged.
_original_run_system_finalizer = phases.run_system_finalizer

def _run_system_finalizer_with_optional_xpadneo_guard(ctx):
    helper = ctx.target / "usr/share/omarchy/install/helpers/flush-packages.sh"
    if helper.is_file():
        source = helper.read_text()
        guard_marker = "# MBR installer: optional Xbox package availability guard"
        if guard_marker not in source:
            guard = r"""# MBR installer: optional Xbox package availability guard
if [[ -n ${OMARCHY_PKG_QUEUE_FILE:-} && -s $OMARCHY_PKG_QUEUE_FILE ]]; then
  if ! pacman -Si linux-omarchy-xpadneo >/dev/null 2>&1 ||
     ! pacman -Si xpadneo >/dev/null 2>&1; then
    filtered_queue="${OMARCHY_PKG_QUEUE_FILE}.mbr-filter.$$"
    if ! awk '$0 != "linux-omarchy-xpadneo" && $0 != "xpadneo"' "$OMARCHY_PKG_QUEUE_FILE" >"$filtered_queue"; then
      rm -f "$filtered_queue"
      echo "ERROR: Could not filter unavailable optional Xbox-controller packages." >&2
      exit 1
    fi
    if ! cmp -s "$filtered_queue" "$OMARCHY_PKG_QUEUE_FILE"; then
      echo "WARNING: Xbox-controller support skipped: linux-omarchy-xpadneo and/or xpadneo is unavailable in this ISO's configured repositories." >&2
      cat "$filtered_queue" >"$OMARCHY_PKG_QUEUE_FILE"
    fi
    rm -f "$filtered_queue"
  fi
fi
"""
            helper.write_text(guard + "\n" + source)
    return _original_run_system_finalizer(ctx)

# On x86_64, Omarchy 4.6.0's system finalizer switches pacman from
# the unsigned offline mirror to signed repositories. The ISO starts building
# the per-machine target keyring in prepare_live, but normally joins/installs
# it later during validation. Install it before the finalizer can invoke pacman.
# Keep the official ARM runtime-managed path unchanged.
_original_run_system_finalizer_with_keyring = _run_system_finalizer_with_optional_xpadneo_guard

def _run_system_finalizer_with_ready_keyring(ctx):
    if not phases._runtime_populates_target_keyring(ctx.target):
        phases._join_target_keyring_init(ctx)
    return _original_run_system_finalizer_with_keyring(ctx)

phases.run_system_finalizer = _run_system_finalizer_with_ready_keyring

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    mbr_backup = os.environ["OMARCHY_MBR_BACKUP"]
    backup_sectors = int(os.environ.get("OMARCHY_MBR_BACKUP_SECTORS", "1"))
    try:
        if not (target / "usr/bin/grub-install").is_file() or not (target / "usr/bin/os-prober").is_file():
            subprocess.run(
                ["arch-chroot", str(target), "pacman", "-S", "--noconfirm", "--needed", "grub", "os-prober"],
                check=True,
            )

        cmdline_path = target / "etc/kernel/cmdline"
        if not cmdline_path.is_file():
            raise RuntimeError(f"{cmdline_path} is missing")
        cmdline = " ".join(cmdline_path.read_text().split())
        required = (
            f"cryptdevice=UUID={luks_uuid}:omarchy_root",
            "root=/dev/mapper/omarchy_root",
            "rootflags=subvol=@",
        )
        for token in required:
            if token not in cmdline:
                raise RuntimeError(f"Omarchy kernel command line is missing {token!r}")

        kernel_files = sorted((target / "boot").glob("vmlinuz-*"))
        if not kernel_files:
            subprocess.run(["arch-chroot", str(target), "mkinitcpio", "-P"], check=True)
            kernel_files = sorted((target / "boot").glob("vmlinuz-*"))
        if not kernel_files:
            raise RuntimeError("No kernel image was produced in /boot")
        kernel_file = kernel_files[0].name
        kernel_suffix = kernel_file.removeprefix("vmlinuz-")
        initrd = target / "boot" / f"initramfs-{kernel_suffix}.img"
        if not initrd.is_file():
            raise RuntimeError(f"Matching initramfs is missing: {initrd.name}")

        boot_uuid = subprocess.check_output(
            ["blkid", "-s", "UUID", "-o", "value", boot_partition], text=True
        ).strip()
        if not boot_uuid:
            raise RuntimeError("Could not read the /boot UUID")

        grub_dir = target / "etc/grub.d"
        grub_dir.mkdir(parents=True, exist_ok=True)
        custom = grub_dir / "09_omarchy"
        custom.write_text(
            "#!/bin/sh\n"
            "cat <<'OMARCHY_GRUB_EOF'\n"
            "menuentry 'Omarchy 4.6.0' --class arch --class gnu-linux --class gnu {\n"
            "    insmod part_msdos\n"
            "    insmod ext2\n"
            f"    search --no-floppy --fs-uuid --set=root {boot_uuid}\n"
            f"    linux /{kernel_file} {cmdline}\n"
            f"    initrd /{initrd.name}\n"
            "}\n"
            "OMARCHY_GRUB_EOF\n"
        )
        custom.chmod(0o755)

        defaults = target / "etc/default/grub"
        with defaults.open("a") as stream:
            stream.write(
                "\n# Omarchy 4.6.0 MBR installer\n"
                "GRUB_DEFAULT=0\n"
                "GRUB_TIMEOUT=5\n"
                "GRUB_DISABLE_LINUX_UUID=true\n"
                "GRUB_DISABLE_OS_PROBER=false\n"
                f'GRUB_CMDLINE_LINUX="{cmdline}"\n'
            )

        subprocess.run(
            ["arch-chroot", str(target), "grub-mkconfig", "-o", "/boot/grub/grub.cfg"],
            check=True,
        )
        grub_cfg = target / "boot/grub/grub.cfg"
        generated = grub_cfg.read_text()
        if "menuentry 'Omarchy 4.6.0'" not in generated or f"cryptdevice=UUID={luks_uuid}:omarchy_root" not in generated:
            raise RuntimeError("Generated GRUB configuration does not contain the encrypted Omarchy boot entry")
        if not any("Windows" in line for line in generated.splitlines()):
            print("WARNING: os-prober did not add a Windows menu entry. Omarchy installation will continue; Windows boot integration can be configured later.")

        subprocess.run(
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        try:
            subprocess.run(
                ["dd", f"if={mbr_backup}", f"of={disk}", "bs=446", "count=1", "conv=notrunc", "status=none"],
                check=True,
            )
            if backup_sectors > 1:
                subprocess.run(
                    ["dd", f"if={mbr_backup}", f"of={disk}", "bs=512", "skip=1", "seek=1",
                     f"count={backup_sectors - 1}", "conv=notrunc", "status=none"],
                    check=True,
                )
            print("Restored the original MBR boot code and embedding area after GRUB setup failed.")
        except Exception as fallback_error:
            try:
                saved = Path("/var/log/omarchy-mbr-before.bin")
                shutil.copy2(mbr_backup, saved)
                print(f"Saved the original MBR backup to {saved}", file=sys.stderr)
            except Exception:
                pass
            print(f"WARNING: boot-code recovery also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER" || die "Could not secure the temporary Omarchy installation runner."
}



run_official_install() {
  # The official orchestrator invokes release helpers by command name.
  # Prefer the exact 4.6.0 live-runtime helpers over the host PATH.
  export PATH="$LIVE_ROOT/usr/local/bin:$PATH"

  # The official 4.6.0 orchestrator uses fixed /usr/share paths. Expose the
  # exact directories from the mounted live runtime to host Python.
  mount_omarchy_runtime_path() {
    local source=$1 target=$2 label=$3
    [[ -d $source ]] || die "Required Omarchy runtime directory is missing: $source"
    if [[ -e $target ]]; then
      [[ -d $target ]] || die "Cannot expose $label: $target exists and is not a directory."
      [[ -z $(find "$target" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] ||
        die "Cannot expose $label safely: $target is not empty."
    else
      mkdir -p "$target" || die "Could not create runtime mountpoint: $target"
      case "$target" in
        /usr/share/omarchy-iso) OMARCHY_ISO_PATH_DIR_CREATED=true ;;
        /usr/share/omarchy) OMARCHY_PATH_DIR_CREATED=true ;;
      esac
    fi
    mount --bind "$source" "$target" || die "Could not expose Omarchy runtime directory $source at $target."
    case "$target" in
      /usr/share/omarchy-iso) OMARCHY_ISO_PATH_BIND_OWNED=true ;;
      /usr/share/omarchy) OMARCHY_PATH_BIND_OWNED=true ;;
    esac
  }

  mount_omarchy_runtime_path "$LIVE_ROOT/usr/share/omarchy-iso" /usr/share/omarchy-iso "ISO orchestrator"
  mount_omarchy_runtime_path "$LIVE_ROOT/usr/share/omarchy" /usr/share/omarchy "Omarchy runtime"

  # The 4.6.0 orchestrator/pacman configuration references this absolute
  # host path. Expose the ISO's read-only SquashFS mirror at that exact path.
  local offline_mirror_source="$LIVE_ROOT/var/cache/omarchy/mirror/offline"
  local offline_mirror_target="/var/cache/omarchy/mirror/offline"
  [[ -d $offline_mirror_source ]] || die "Omarchy's offline package mirror is missing: $offline_mirror_source"
  if mountpoint -q "$offline_mirror_target"; then
    die "Refusing to replace an existing mount at $offline_mirror_target."
  fi
  if [[ -e $offline_mirror_target ]]; then
    [[ -d $offline_mirror_target ]] || die "Offline mirror mountpoint exists but is not a directory: $offline_mirror_target"
    [[ -z $(find "$offline_mirror_target" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] ||
      die "Offline mirror mountpoint is not empty; refusing to hide existing contents: $offline_mirror_target"
  else
    mkdir -p "$offline_mirror_target" || die "Could not create offline mirror mountpoint: $offline_mirror_target"
  fi
  mount --bind "$offline_mirror_source" "$offline_mirror_target" || die "Could not expose the ISO offline mirror at $offline_mirror_target."
  OFFLINE_MIRROR_BIND_OWNED=true
  mount -o remount,bind,ro "$offline_mirror_target" || die "Could not make the exposed offline package mirror read-only."

  export OMARCHY_PATH="/usr/share/omarchy"
  export OMARCHY_INSTALL="/usr/share/omarchy/install"
  if [[ -r $LIVE_ROOT/root/omarchy_mirror ]]; then export OMARCHY_MIRROR="$(cat "$LIVE_ROOT/root/omarchy_mirror")"; fi
  if [[ -r $LIVE_ROOT/root/omarchy_iso_ref ]]; then export OMARCHY_ISO_REF="$(cat "$LIVE_ROOT/root/omarchy_iso_ref")"; fi
  if [[ -r $LIVE_ROOT/usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source "$LIVE_ROOT/usr/share/omarchy-iso/package-targets" || die "Could not load Omarchy's package-target definitions."
    export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE
    [[ -n ${OMARCHY_NVIM_PACKAGE:-} ]] && export OMARCHY_NVIM_PACKAGE || true
  fi
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_INSTALL_STATE_DIR="/run/omarchy-install"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_TARGET_MOUNT="$TARGET_MOUNT"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"
  export OMARCHY_MBR_BACKUP="$BACKUP_DIR/mbr.before"
  export OMARCHY_MBR_BACKUP_SECTORS="$MBR_BACKUP_SECTORS"

  write_official_runner
  touch "$INSTALL_LOG" || die "Could not create the Omarchy installation log."
  mkdir -p /run/omarchy-install || die "Could not create the Omarchy runtime state directory."
  # Run the official 4.6.0 Python orchestrator in the running Arch Live
  # environment. Its Python/archinstall dependencies belong to Arch Live;
  # they must not be looked up inside the separately mounted SquashFS.
  # The prepared target already lives at $TARGET_MOUNT, and both official
  # pre-mounted configuration paths are set to that exact location.
  : > "$INSTALL_LOG" || die "Could not reset the Omarchy installation log."
  # Keep the outer full-screen interface clean. Capture every byte of the
  # official Python installer stdout/stderr in BOTH logs, not just a tail.
  printf '\n===== Omarchy Python installer started: %s =====\n' "$(date --iso-8601=seconds 2>/dev/null || date)" >>"$OMARCHY_INSTALLER_LOG"
  if python3 "$INSTALL_RUNNER" 2>&1 | tee -a "$INSTALL_LOG" "$OMARCHY_INSTALLER_LOG" >/dev/null; then
    printf '===== Omarchy Python installer completed successfully =====\n' >>"$OMARCHY_INSTALLER_LOG"
  else
    local install_rc=$?
    printf '===== Omarchy Python installer failed (exit %s) =====\n' "$install_rc" >>"$OMARCHY_INSTALLER_LOG"
    die "Omarchy 4.6.0 Python installer failed in Arch Live (exit code $install_rc). Full output: $OMARCHY_INSTALLER_LOG" "$install_rc"
  fi
}
perform_installation() {
  set_install_progress 1 "Starting Omarchy 4.6.0 installation..."
  set_install_progress 3 "Checking the mounted Omarchy 4.6.0 runtime..."
  check_official_runtime
  set_install_progress 5 "Checking the selected partition and MBR layout..."
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."
  if [[ ${VERIFY_MEDIA:-true} == true ]]; then
    verify_install_media
  else
    printf 'User skipped root-image and offline package-mirror verification. These checks were NOT passed.\n' | tee -a "$INSTALL_LOG" "$INSTALLER_LOG"
  fi
  create_partition_layout
  format_and_mount_target
  set_install_progress 32 "Writing the Omarchy installation configuration..."
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH
  set_install_progress 35 "Starting the official Omarchy 4.6.0 installer..."
  run_official_install
}
render() {
  $TTY_OK || return 0
  local i left line
  if [[ ${SCREEN_DRAWN:-false} == false ]]; then
    printf '\033[2J\033[H'
    SCREEN_DRAWN=true
  else
    printf '\033[H'
  fi
  left=$(((TERM_COLS - BOX_W) / 2))
  (( left < 0 )) && left=0
  pad=$(printf '%*s' "$left" '')

  printf '%s%s┌%s┐%s\n' "$pad" "$RED" "$(repeat_char '─' "$((BOX_W - 2))")" "$RESET"
  frame_line "$GREEN" "$APP_NAME"
  frame_rule
  if [[ ${PAGE:-welcome} == partition ]]; then
    frame_line "$GREEN" "SELECT INSTALLATION PARTITION"
    frame_line "$WHITE" "Choose the existing partition for Omarchy 4.6.0."
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      frame_line "$RED" "Selected root and verified existing /boot will be reformatted."
    else
      frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
    fi
    frame_rule
    if (("${#PARTITIONS[@]}" == 0)); then
      frame_line "$RED" "No partitions were detected."
    else
      for i in "${!PARTITIONS[@]}"; do
        IFS='|' read -r part_name part_size part_fs <<<"${PARTITIONS[i]}"
        frame_line "$WHITE" " [$((i + 1))]  $part_name  $part_size  ${part_fs:-unknown}"
      done
    fi
    frame_rule
    frame_line "$GREEN" "STATUS"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Select a partition number.}"
    frame_line "$WHITE" "Enter the number at the prompt below the frame."
  elif [[ ${PAGE:-welcome} == bootloader ]]; then
    frame_line "$GREEN" "SELECT BOOTLOADER"
    frame_line "$WHITE" "[1] Limine — 2 GiB FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — 2 GiB ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Omarchy's username rules apply; reserved names are not allowed."
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Enter a username.}"
  elif [[ ${PAGE:-welcome} == password ]]; then
    frame_line "$GREEN" "SET PASSWORD"
    frame_line "$WHITE" "One password will be used for your user, root and LUKS."
    frame_line "$WHITE" "A * is shown for each character typed."
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Enter a strong password.}"
  elif [[ ${PAGE:-welcome} == keyboard ]]; then
    frame_line "$GREEN" "SELECT KEYBOARD LAYOUT"
    frame_line "$WHITE" "Choose the layout for the installed system."
    frame_rule
    local shown=0
    for i in "${!KEYBOARD_MATCH_LABELS[@]}"; do
      (( shown < 8 )) || break
      frame_line "$WHITE" " [$((i + 1))] ${KEYBOARD_MATCH_LABELS[i]}"
      shown=$((shown + 1))
    done
    frame_line "$WHITE" "Search: ${KEYBOARD_FILTER:-all layouts}"
    (("${#KEYBOARD_MATCH_LABELS[@]}" > 0)) || frame_line "$RED" "No matches. Search again with S."
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Select a layout number.}"
  elif [[ ${PAGE:-welcome} == timezone ]]; then
    frame_line "$GREEN" "SELECT TIMEZONE"
    frame_line "$WHITE" "Search the official system timezone list."
    frame_rule
    frame_line "$WHITE" "Search: ${TIMEZONE_FILTER:-all timezones}"
    (("${#TIMEZONE_MATCHES[@]}" > 0)) || frame_line "$RED" "No matches. Search again with S."
    local shown=0
    for i in "${!TIMEZONE_MATCHES[@]}"; do
      (( shown < 8 )) || break
      frame_line "$WHITE" " [$((i + 1))] ${TIMEZONE_MATCHES[i]}"
      shown=$((shown + 1))
    done
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Enter a number, or type S to search.}"
  elif [[ ${PAGE:-welcome} == summary ]]; then
    frame_line "$GREEN" "REVIEW INSTALLATION"
    frame_line "$WHITE" "Partition : ${TARGET_PARTITION:-unset} (${TARGET_SIZE:-?}, current: ${TARGET_FS:-unknown})"
    frame_line "$WHITE" "Boot      : ${BOOT_PARTITION:-pending} (${BOOT_SIZE_LABEL} ${BOOT_FS:-unset})"
    frame_line "$WHITE" "Root      : ${ROOT_SIZE_LABEL} (LUKS2 containing Btrfs)"
    frame_line "$WHITE" "Subvols   : @, @home, @log, @pkg"
    frame_line "$WHITE" "Drive     : ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "Bootloader: ${BOOTLOADER:-unset}"
    if [[ $BOOTLOADER == "GRUB" ]]; then
      frame_line "$WHITE" "Windows   : GRUB detection is best-effort; it can be configured later."
    fi
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      frame_line "$WHITE" "Existing /boot: ${BOOT_PARTITION} (${BOOT_FS}); partition boundaries stay unchanged."
    else
      frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    fi
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "Installation Progress - ${INSTALL_PROGRESS}%"
    draw_progress_bar
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset}"
    if [[ ${REUSE_BOOT_PARTITION:-false} == true ]]; then
      frame_line "$WHITE" "Reusing /boot: ${BOOT_PARTITION} (${BOOT_FS}, ${BOOT_SIZE_LABEL})"
    else
      frame_line "$WHITE" "New /boot: ${BOOT_PARTITION:-pending} (${BOOT_FS:-unset}, ${BOOT_SIZE_LABEL})"
    fi
    frame_line "$WHITE" "Root: LUKS2 containing Btrfs"
    frame_line "$WHITE" "Installer log: $INSTALLER_LOG"
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot when ready."
    frame_line "$WHITE" "The official Omarchy dashboard handles the final reboot prompt."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_line "$WHITE" "Reason: ${FAILURE_REASON:-not captured}"
    frame_line "$WHITE" "Stage: ${FAILURE_STAGE:-unknown}"
    frame_line "$WHITE" "Exit code: ${FAILURE_EXIT_CODE:-unknown}"
    frame_rule
    frame_line "$WHITE" "Last installer output:"
    if [[ -n ${FAILURE_LOG_TAIL//[[:space:]]/} ]]; then
      while IFS= read -r error_line; do
        [[ -n $error_line ]] && frame_line "$WHITE" "$error_line"
      done <<<"$FAILURE_LOG_TAIL"
    else
      frame_line "$WHITE" "No recent output captured; consult the full log."
    fi
    frame_line "$WHITE" "Installer log: $INSTALLER_LOG"
    frame_line "$WHITE" "Omarchy output: $OMARCHY_INSTALLER_LOG"
    frame_line "$WHITE" "Do not assume the target is bootable."
    frame_line "$WHITE" "Boot-code recovery depends on the selected bootloader; see the log."
  else
    frame_line "$GREEN" "SYSTEM OVERVIEW"
    frame_line "$WHITE" "ISO       $ISO"
    frame_line "$WHITE" "Boot mode $BOOT_MODE"
    frame_line "$WHITE" "Target    Not selected"
    frame_rule
    frame_line "$GREEN" "INSTALLATION STAGES"
    for i in "${!STAGES[@]}"; do
      frame_line "$WHITE" "[${STAGE_STATE[i]}] ${STAGES[i]}"
      frame_line "$WHITE" "       ${STAGE_NOTE[i]}"
    done
    frame_rule
    frame_line "$GREEN" "DETECTED STORAGE"
    while IFS= read -r line; do frame_line "$WHITE" "$line" hard; done <<<"$DISK_ROWS"
    frame_rule
    frame_line "$GREEN" "STATUS"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing...}"
    if [[ ${MENU_ACTIVE:-false} == true ]]; then
      frame_line "$GREEN" " [ P ]  PROCEED          [ C ]  CANCEL"
      frame_line "$WHITE" "Select with P or C."
    fi
  fi
  printf '%s%s└%s┘%s\n' "$pad" "$RED" "$(repeat_char '─' "$((BOX_W - 2))")" "$RESET"
  printf '\033[J'
}

set_stage() {
  local index=$1 state=$2 note=$3
  STAGE_STATE[index]=$state
  STAGE_NOTE[index]=$note
  render
}

STATUS_MESSAGE="Starting safe preflight..."
render
set_stage 0 " OK " "Running as root; required utilities are available."
set_stage 1 " OK " "Found ISO beside this script; automatic checksum scan disabled."

if [[ $BOOT_MODE != "Legacy BIOS" ]]; then
  set_stage 2 "FAIL" "Reboot the live USB in Legacy/CSM mode."
  STATUS_MESSAGE="Preflight stopped: Legacy BIOS is required."
  render
  $TTY_OK && { printf '\nPress Enter to exit...'; read -r _ </dev/tty; }
  exit 1
fi
set_stage 2 " OK " "Legacy BIOS detected."
STATUS_MESSAGE="Checking mounted ISO and all Omarchy runtime assets..."
render
check_official_runtime
set_stage 3 " OK " "ISO, live SquashFS, installer engine, helpers, offline mirror and host dependencies verified."
set_stage 4 "WAIT" "Select a target partition; disk-specific safety checks run before installation."
STATUS_MESSAGE="Preflight passed. ISO and live runtime are mounted read-only; no target disk was changed."
MENU_ACTIVE=true
render

if $TTY_OK; then
  while true; do
    IFS= read -r -n1 choice </dev/tty || choice=""
    case "${choice,,}" in
      p)
        MENU_ACTIVE=false
        mapfile -t PARTITIONS < <(lsblk -rpn -o NAME,SIZE,TYPE,FSTYPE 2>/dev/null | awk '$3 == "part" { printf "%s|%s|%s\n", $1, $2, $4 }')
        PAGE=partition
        STATUS_MESSAGE="Select the partition number."
        render
        if (("${#PARTITIONS[@]}" == 0)); then
          printf '\nNo partitions available. Press Enter to return...'
          read -r _ </dev/tty
          PAGE=welcome
          MENU_ACTIVE=true
          STATUS_MESSAGE="No partitions detected."
          render
          continue
        fi
        printf '\nPartition number (or C to cancel): '
        IFS= read -r selection </dev/tty
        if [[ ${selection,,} == c ]]; then
          PAGE=welcome
          MENU_ACTIVE=true
          STATUS_MESSAGE="Returned to the welcome screen. No disks were changed."
          render
          continue
        fi
        if [[ $selection =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#PARTITIONS[@]} )); then
          IFS='|' read -r TARGET_PARTITION TARGET_SIZE TARGET_FS <<<"${PARTITIONS[selection-1]}"
          TARGET_DISK="$(lsblk -no PKNAME "$TARGET_PARTITION" 2>/dev/null | head -n1)"
          [[ -n $TARGET_DISK ]] && TARGET_DISK="/dev/$TARGET_DISK" || TARGET_DISK="unknown"
          PAGE=bootloader
          STATUS_MESSAGE="Choose Limine or GRUB."
          render
          printf '\nBootloader [1/2]: '
          IFS= read -r selection </dev/tty
          case "$selection" in
            1) BOOTLOADER="Limine"; BOOT_FS="FAT32";;
            2) BOOTLOADER="GRUB"; BOOT_FS="ext4";;
            *) STATUS_MESSAGE="Invalid bootloader choice."; render; read -r -p "Press Enter to exit..." _ </dev/tty; exit 2;;
          esac
          check_official_runtime
          prepare_partition_plan
          set_stage 4 " OK " "Omarchy 4.6.0 engine found; MBR layout passed safety checks."
          PAGE=username
          STATUS_MESSAGE="Enter a username."
          render
          while true; do
            printf '\nUsername: '
            IFS= read -r USERNAME </dev/tty
            username=$USERNAME
            if [[ $USERNAME =~ $OMARCHY_USERNAME_PATTERN ]] &&
              ! [[ $USERNAME =~ $OMARCHY_RESERVED_USERNAMES ]] &&
              ! omarchy_username_taken "$USERNAME"; then
              break
            fi
            STATUS_MESSAGE="Invalid, reserved or already-used username. Follow Omarchy's username rules."
            render
          done
          PAGE=password
          STATUS_MESSAGE="Enter and confirm the shared password."
          render
          while true; do
            printf '\nPassword: '
            read_secret_stars PASSWORD
            printf 'Confirm password: '
            read_secret_stars PASSWORD_CONFIRM
            printf '\n'
            [[ -n $PASSWORD && $PASSWORD == "$PASSWORD_CONFIRM" ]] && break
            unset PASSWORD PASSWORD_CONFIRM
            STATUS_MESSAGE="Passwords empty or did not match. Try again."
            render
          done
          unset PASSWORD_CONFIRM

          PAGE=keyboard
          KEYBOARD_FILTER=""
          filter_keyboards
          STATUS_MESSAGE="Enter a number, or type S to search."
          render
          while true; do
            printf '\nKeyboard number or S to search (C to cancel): '
            IFS= read -r selection </dev/tty
            case "${selection,,}" in
              s)
                printf 'Filter (e.g. German or English): '
                IFS= read -r KEYBOARD_FILTER </dev/tty
                filter_keyboards
                STATUS_MESSAGE="Choose from the filtered keyboard layouts."
                render
                ;;
              c)
                STATUS_MESSAGE="Keyboard selection cancelled."
                render
                read -r -p "Press Enter to exit..." _ </dev/tty
                exit 2
                ;;
              *)
                if [[ $selection =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#KEYBOARD_MATCH_LABELS[@]} )); then
                  KEYBOARD_LABEL=${KEYBOARD_MATCH_LABELS[selection-1]}
                  KEYBOARD_MAP=${KEYBOARD_MATCH_MAPS[selection-1]}
                  KEYBOARD_INPUT_METHOD=${KEYBOARD_MATCH_INPUT_METHODS[selection-1]}
                  KEYBOARD_XKB_LAYOUT=${KEYBOARD_MATCH_XKB_LAYOUTS[selection-1]}
                  break
                fi
                STATUS_MESSAGE="Invalid keyboard selection. Search or choose a listed number."
                render
                ;;
            esac
          done

          mapfile -t ALL_TIMEZONES < <(timedatectl list-timezones 2>/dev/null)
          (("${#ALL_TIMEZONES[@]}" > 0)) || die "Could not read the system timezone database."
          TIMEZONE_FILTER=""
          filter_timezones
          PAGE=timezone
          STATUS_MESSAGE="Enter a number, or type S to search."
          render
          while true; do
            printf '\nTimezone number or S to search (C to cancel): '
            IFS= read -r selection </dev/tty
            case "${selection,,}" in
              s)
                printf 'Filter (e.g. Europe/ or Tehran): '
                IFS= read -r TIMEZONE_FILTER </dev/tty
                filter_timezones
                STATUS_MESSAGE="Choose from the filtered timezone list."
                render
                ;;
              c)
                STATUS_MESSAGE="Timezone selection cancelled."
                render
                read -r -p "Press Enter to exit..." _ </dev/tty
                exit 2
                ;;
              *)
                if [[ $selection =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#TIMEZONE_MATCHES[@]} )); then
                  TIMEZONE=${TIMEZONE_MATCHES[selection-1]}
                  break
                fi
                STATUS_MESSAGE="Invalid timezone selection. Search or choose a listed number."
                render
                ;;
            esac
          done

          HOSTNAME=$(generate_omarchy_hostname "$USERNAME")
          PAGE=summary
          STATUS_MESSAGE="Confirm only if all details are correct."
          render
          printf '\nConfirm installation? [y/N]: '
          IFS= read -r confirm </dev/tty
          if [[ ${confirm,,} == y || ${confirm,,} == yes ]]; then
            VERIFY_MEDIA=true
            printf '\nVerify the Omarchy root image and offline package mirrors? [Y/n]: '
            IFS= read -r verify_choice </dev/tty
            case "${verify_choice,,}" in
              n|no) VERIFY_MEDIA=false ;;
              *) VERIFY_MEDIA=true ;;
            esac
            if perform_installation; then
              INSTALL_SUCCESS=true
              # The official Omarchy dashboard owns the final reboot prompt.
              exit 0
            else
              install_rc=$?
              FAILURE_REASON="Installation returned a non-zero status without a more specific stop message."
              FAILURE_EXIT_CODE=$install_rc
              FAILURE_STAGE="${STATUS_MESSAGE:-Installation}"
              FAILURE_LOG_TAIL="$(sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g' "$INSTALLER_LOG" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 5 || true)"
              PAGE=error
              STATUS_MESSAGE="Installation failed (exit code $install_rc)."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 1
            fi
          fi
          unset PASSWORD PASSWORD_CONFIRM
          STATUS_MESSAGE="Cancelled. No disks were changed."
          render
          printf '\n\033[?25h'
          read -r -p "Press Enter to exit safely... " _ </dev/tty
          exit 0
        fi
        PAGE=partition
        STATUS_MESSAGE="Invalid selection. No disks were changed."
        render
        printf '\nPress Enter to return to the welcome screen...'
        read -r _ </dev/tty
        PAGE=welcome
        MENU_ACTIVE=true
        STATUS_MESSAGE="Ready. No partitions mounted, formatted, or changed."
        render
        continue
        ;;
      c)
        MENU_ACTIVE=false
        STATUS_MESSAGE="Cancelled by user. No disks were changed."
        render
        exit 0
        ;;
      *)
        STATUS_MESSAGE="Invalid choice. Press P to proceed or C to cancel."
        render
        ;;
    esac
  done
else
  printf '%s\n' "Interactive menu requires a terminal; no disks were changed."
  exit 2
fi

