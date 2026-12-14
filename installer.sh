#!/usr/bin/env bash
#
# Omarchy 4.6.0 — Legacy BIOS/MBR installer
#
# Full-screen status UI and safe preflight. The partition-target installation
# engine is deliberately not enabled until the ISO's protected-install BIOS
# path is implemented; the stock full-disk path can erase the entire drive.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ISO="$SCRIPT_DIR/omarchy-4.6.0-x86.iso"
APP_NAME="OMARCHY 4.6.0  /  MBR INSTALLER"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run from the Arch live environment as root."
[[ -f "$ISO" ]] || die "ISO not found beside installer.sh: $ISO"
for cmd in lsblk findmnt sfdisk blkid timedatectl awk sed; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command missing: $cmd"
done

TTY_OK=false
[[ -t 1 && -t 0 ]] && TTY_OK=true
ALT_SCREEN=false
if $TTY_OK; then
  printf '\033[?1049h\033[?25l'
  ALT_SCREEN=true
fi

cleanup() {
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH
  if [[ -n ${INSTALL_WORK_DIR:-} ]]; then
    rm -rf "$INSTALL_WORK_DIR"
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

# Load the exact keyboard labels, console maps and input-method metadata from Omarchy 4.6.0.
OMARCHY_PATH=${OMARCHY_PATH:-/usr/share/omarchy}
if [[ -r /usr/share/omarchy/install/provisioning/setup-form.sh ]]; then
  # shellcheck disable=SC1091
  source /usr/share/omarchy/install/provisioning/setup-form.sh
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
      maker=vm
      model=""
      ;;
    *)
      case "${vendor,,}" in *"to be filled"*|*"system manufacturer"*|*"default string"*|*"not applicable"*) vendor="" ;; esac
      case "${model,,}" in *"to be filled"*|*"system product name"*|*"default string"*|*"not applicable"*) model="" ;; esac
      first=$(printf '%s' "${vendor%% *}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
      case "$first" in
        asustek) maker=asus ;;
        micro-star) maker=msi ;;
        hewlett-packard) maker=hp ;;
        *) maker=$first ;;
      esac
      model=$(sed -E 's/\([^)]*\)//g' <<<"$model" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/ /g')
      read -r -a words <<<"$model"
      if [[ ${words[0]:-} == "$maker" || ${words[0]:-} == "$first" ]]; then
        words=("${words[@]:1}")
      fi
      model="${words[0]:-}${words[1]:-}"
      maker=${maker:0:12}
      model=${model:0:16}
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
INSTALL_CONFIG="$INSTALL_WORK_DIR/user_configuration.json"
INSTALL_CREDS="$INSTALL_WORK_DIR/user_credentials.json"
INSTALL_RUNNER="$INSTALL_WORK_DIR/run_official_installer.py"
INSTALL_LOG="/var/log/omarchy-install.log"
INSTALL_STATE="/run/omarchy-install/state.json"
TARGET_MOUNT="/mnt"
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
  for cmd in parted partprobe blockdev sfdisk wipefs mkfs.fat mkfs.ext4 \
    cryptsetup btrfs mount umount udevadm jq openssl arch-chroot pacman \
    python3 findmnt losetup swapon; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required installation command missing: $cmd"
  done

  [[ -x /usr/local/bin/omarchy-iso-install ]] || die "This is not the Omarchy 4.6.0 live environment: omarchy-iso-install is missing."
  [[ -x /usr/local/bin/omarchy-install-dashboard ]] || die "Omarchy installation dashboard is missing."
  [[ -x /usr/local/bin/omarchy-luks-calibrate ]] || die "Omarchy's LUKS calibration helper is missing."
  [[ -x /usr/local/bin/omarchy-wait-root-image-verify ]] || die "Omarchy's root-image verification helper is missing."
  [[ -r /usr/share/omarchy/install/provisioning/setup-form.sh ]] || die "Omarchy 4.6.0 setup form is missing."
  [[ -r /usr/share/omarchy-iso/orchestrator/phases_impl.py ]] || die "Omarchy 4.6.0 installation engine is missing."
  [[ -s /run/archiso/bootmnt/arch/x86_64/omarchy-root.sfs ]] || die "Omarchy's root image is not available from the booted ISO."

  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
    runtime_package=${OMARCHY_RUNTIME_PACKAGE:-$runtime_package}
  fi
  version=$(pacman -Q "$runtime_package" 2>/dev/null | awk '{print $2}' | cut -d- -f1) || true
  [[ $version == 4.6.0* ]] || die "Expected Omarchy 4.6.0 live media; detected $runtime_package version: ${version:-unknown}."
  [[ $(uname -m) == "x86_64" ]] || die "This MBR installer currently supports x86_64 only."

  SCRIPT_SOURCE_DISK=$(disk_for_source "$(findmnt -no SOURCE -T "$SCRIPT_DIR" 2>/dev/null | head -n1)" || true)
  LIVE_SOURCE_DISK=$(disk_for_source "$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null | head -n1)" || true)
}

prepare_partition_plan() {
  local pttype rm tran table target_line primary_count max_logical n
  local alignment_sectors boot_sectors root_sectors root_bytes overlap

  [[ $TARGET_DISK != "unknown" && -b $TARGET_DISK ]] || die "Could not identify the parent disk for $TARGET_PARTITION."
  [[ $(lsblk -dnro TYPE "$TARGET_PARTITION" 2>/dev/null) == "part" ]] || die "The selected target is not a normal disk partition."
  pttype=$(lsblk -dnro PTTYPE "$TARGET_DISK" 2>/dev/null | head -n1)
  [[ $pttype == "dos" || $pttype == "msdos" ]] || die "The target disk must use an MBR/DOS partition table; detected: ${pttype:-unknown}."

  IFS=' ' read -r rm tran < <(lsblk -dnro RM,TRAN "$TARGET_DISK" 2>/dev/null)
  [[ $rm != "1" && $tran != "usb" ]] || die "The selected target is on a removable/USB disk. Choose the internal installation disk instead."
  [[ $TARGET_DISK != "$SCRIPT_SOURCE_DISK" ]] || die "The selected target contains installer.sh. The installer USB is protected."
  [[ $TARGET_DISK != "$LIVE_SOURCE_DISK" ]] || die "The selected target is the currently booted Omarchy installation medium."
  mkdir -p "$TARGET_MOUNT"
  if findmnt -rn -M "$TARGET_MOUNT" >/dev/null 2>&1; then
    die "$TARGET_MOUNT is already a mountpoint. Unmount it before installing."
  fi
  [[ -z $(find "$TARGET_MOUNT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] ||
    die "$TARGET_MOUNT is not empty. Clear it before installing."
  [[ ! -e $ROOT_MAPPER ]] || die "$ROOT_MAPPER already exists. Close or inspect that mapping before installing."
  if [[ $BOOTLOADER == "Limine" ]] && lsblk -nrpo FSTYPE "$TARGET_DISK" 2>/dev/null | grep -iq ntfs; then
    die "An NTFS partition exists on this disk. To protect a possible Windows installation, choose GRUB or select another disk."
  fi

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] || die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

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
  local luks_type existing_boot
  luks_type=$(blkid -s TYPE -o value "$TARGET_PARTITION" 2>/dev/null || true)
  [[ $luks_type != "crypto_LUKS" ]] || die "The selected partition is already LUKS-encrypted. It may be from an earlier install attempt; inspect the layout before retrying."
  existing_boot=$(awk -F: -v n="$TARGET_PART_NUM" -v e="$TARGET_END" -v b="$boot_sectors" -v a="$alignment_sectors" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      s=$2; z=$3; sub(/s$/, "", s); sub(/s$/, "", z);
      if (s == e+1 && (z-s+1) >= b-a && (z-s+1) <= b+a) found=$1
    }
    END {print found}
  ' <<<"$table")
  [[ -z $existing_boot ]] || die "A roughly 2 GiB partition immediately follows the selected partition. This may be a /boot from an earlier attempt; refusing to split the target again."
  local first_partition_start
  first_partition_start=$(awk -F: '$1 ~ /^[0-9]+$/ {a=$2; sub(/s$/, "", a); if (min == "" || a < min) min=a} END {print min+0}' <<<"$table")
  (( first_partition_start > 0 )) || die "Could not determine the first partition boundary for MBR backup."
  MBR_BACKUP_SECTORS=$((first_partition_start * TARGET_SECTOR_SIZE / 512))
  (( MBR_BACKUP_SECTORS >= 1 )) || MBR_BACKUP_SECTORS=1

  # Keep the new boot partition inside the selected partition's old boundaries.
  # The root partition keeps its original start and partition number.
  BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
  BOOT_START=$((BOOT_END - boot_sectors + 1))
  ROOT_END=$((BOOT_START - 1))
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."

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
  [[ -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."

  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}

verify_install_media() {
  PAGE=progress
  STATUS_MESSAGE="Verifying the Omarchy 4.6.0 root image before touching the disk..."
  render
  mkdir -p "$INSTALL_WORK_DIR" /var/log || die "Could not create the temporary installer directory."
  chmod 700 "$INSTALL_WORK_DIR" || die "Could not secure the temporary installer directory."
  if ! /usr/local/bin/omarchy-wait-root-image-verify >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's root-image verification failed. No partitions have been changed. See $INSTALL_LOG."
  fi
}

create_partition_layout() {
  local backup="$INSTALL_WORK_DIR/partition-table.before"
  local actual_line actual_num actual_end actual_root_end parted_fs
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" || die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$INSTALL_WORK_DIR/mbr.before" bs=512 count="$MBR_BACKUP_SECTORS" status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR boot sector."

  STATUS_MESSAGE="Resizing only $TARGET_PARTITION and creating the new $BOOT_FS /boot partition..."
  render
  if ! parted -s "$TARGET_DISK" unit s resizepart "$TARGET_PART_NUM" "${ROOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    die "Could not safely shorten the selected partition. No filesystem has been formatted."
  fi
  parted_fs=${BOOT_FS,,}
  if ! parted -s "$TARGET_DISK" unit s mkpart "$BOOT_PART_KIND" "$parted_fs" "${BOOT_START}s" "${BOOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "Could not create the new /boot partition. The original partition table was restored where possible."
  fi

  partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || {
    die "The partition table was written, but the kernel could not reload it. Reboot the live USB before continuing."
  }
  udevadm settle >>"$INSTALL_LOG" 2>&1

  # Resolve the new partition by its exact start sector instead of assuming
  # how parted assigned the MBR partition number.
  actual_line=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v s="${BOOT_START}s" '$2 == s {print $1 ":" $3}')
  [[ -n $actual_line ]] || die "The new /boot partition was not found after the partition-table update."
  IFS=: read -r actual_num actual_end <<<"$actual_line"
  actual_root_end=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $3}')
  [[ $actual_end == "${BOOT_END}s" && $actual_root_end == "${ROOT_END}s" ]] || {
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "The partition editor did not create the exact planned boundaries. The original partition table was restored where possible."
  }

  BOOT_PART_NUM=$actual_num
  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] ||
    die "The new partition device nodes did not appear. Reboot the live USB; do not rerun formatting commands."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  STATUS_MESSAGE="Formatting the new /boot partition and creating the encrypted root..."
  render
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not clear the selected partition signatures. Reboot before retrying."

  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not format the new FAT32 /boot partition."
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1 ||
      die "Could not format the new ext4 /boot partition."
  fi

  if ! printf '%s' "$PASSWORD" | /usr/local/bin/omarchy-luks-calibrate format "$TARGET_PARTITION" >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's LUKS2 formatting helper failed. Reboot before retrying."
  fi
  cryptsetup open --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1 ||
    die "Could not open the new LUKS2 container."
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG") ||
    die "Could not read the new LUKS UUID."
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."

  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not create Btrfs inside the LUKS2 container."
  mkdir -p "$top" || die "Could not create the temporary Btrfs mountpoint."
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the new Btrfs filesystem."
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not create the @ subvolume."
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not create the @home subvolume."
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not create the @log subvolume."
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not create the @pkg subvolume."
  umount "$top" >>"$INSTALL_LOG" 2>&1 || die "Could not unmount the Btrfs top-level mount."

  mkdir -p "$TARGET_MOUNT" || die "Could not create the target mountpoint."
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1 ||
    die "Could not mount the @ root subvolume."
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
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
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
  cat >"$INSTALL_RUNNER" <<'PY'
import os
import re
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

# The official pre-mounted Limine routine assumes UEFI. Reuse Omarchy's own
# BIOS installer for the prepared /boot partition instead.
original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if bootloader == "GRUB":
        # GRUB will own the MBR; leave the original boot code untouched until
        # the GRUB config and any Windows chainload entry have been validated.
        return
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=boot_device))

phases._install_pre_mounted_limine = install_pre_mounted_limine

if bootloader == "GRUB":
    original_finalize_limine = phases.finalize_limine_boot

    def finalize_limine_for_grub(ctx):
        real_run = subprocess.run

        def run_without_limine_mbr(args, *run_args, **run_kwargs):
            command = args if isinstance(args, (list, tuple)) else run_kwargs.get("args")
            if (
                isinstance(command, (list, tuple))
                and len(command) >= 3
                and command[0] == "arch-chroot"
                and command[1] == str(ctx.target)
                and command[2] == "limine-install"
            ):
                print("Skipping Limine MBR installation; GRUB was selected.")
                return subprocess.CompletedProcess(command, 0)
            return real_run(args, *run_args, **run_kwargs)

        subprocess.run = run_without_limine_mbr
        try:
            return original_finalize_limine(ctx)
        finally:
            subprocess.run = real_run

    phases.finalize_limine_boot = finalize_limine_for_grub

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

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    mbr_backup = os.environ["OMARCHY_MBR_BACKUP"]
    disk_fstypes = subprocess.run(
        ["lsblk", "-nrpo", "FSTYPE", disk], capture_output=True, text=True, check=True
    ).stdout.lower().split()
    ntfs_present = any(fs in ("ntfs", "ntfs3") for fs in disk_fstypes)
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
            raise RuntimeError("Could not read the ext4 /boot UUID")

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
        if ntfs_present and not re.search(r"menuentry .*Windows", generated, re.IGNORECASE):
            raise RuntimeError("An NTFS partition exists, but os-prober did not produce a Windows entry; refusing to replace the original MBR boot code")

        subprocess.run(
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        # Preserve the previous MBR boot code if an NTFS/Windows partition is present.
        try:
            if ntfs_present:
                backup_sectors = int(os.environ.get("OMARCHY_MBR_BACKUP_SECTORS", "1"))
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
                print("Restored the original MBR boot code and embedding area to protect the existing boot path.")
            else:
                subprocess.run(
                    ["arch-chroot", str(target), "mkdir", "-p", "/boot/limine"],
                    check=True,
                )
                subprocess.run(
                    ["arch-chroot", str(target), "cp", "/usr/share/limine/limine-bios.sys", "/boot/limine/limine-bios.sys"],
                    check=True,
                )
                subprocess.run(
                    ["arch-chroot", str(target), "limine", "bios-install", disk],
                    check=True,
                )
                phases._write_limine_pacman_hook(
                    target,
                    f"/usr/bin/limine bios-install {disk} && /usr/bin/cp /usr/share/limine/limine-bios.sys /boot/limine/",
                )
                print("GRUB setup failed; installed Omarchy's Limine BIOS boot code as a fallback.")
        except Exception as fallback_error:
            print(f"WARNING: boot-code recovery also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER" || die "Could not secure the temporary Omarchy installation runner."
}

run_official_install() {
  export OMARCHY_PATH="/usr/share/omarchy"
  export OMARCHY_INSTALL="/usr/share/omarchy/install"
  if [[ -r /root/omarchy_mirror ]]; then export OMARCHY_MIRROR="$(cat /root/omarchy_mirror)"; fi
  if [[ -r /root/omarchy_iso_ref ]]; then export OMARCHY_ISO_REF="$(cat /root/omarchy_iso_ref)"; fi
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
    export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE OMARCHY_NVIM_PACKAGE
  fi
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_INSTALL_STATE_DIR="/run/omarchy-install"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"
  export OMARCHY_MBR_BACKUP="$INSTALL_WORK_DIR/mbr.before"
  export OMARCHY_MBR_BACKUP_SECTORS="$MBR_BACKUP_SECTORS"

  write_official_runner
  touch "$INSTALL_LOG" || die "Could not create the Omarchy installation log."
  mkdir -p /run/omarchy-install || die "Could not create the Omarchy installation state directory."
  /usr/local/bin/omarchy-install-dashboard \
    "$INSTALL_LOG" "$INSTALL_STATE" -- /usr/bin/python3 "$INSTALL_RUNNER"
}

perform_installation() {
  check_official_runtime
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  verify_install_media
  create_partition_layout
  format_and_mount_target
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH

  STATUS_MESSAGE="Handing the prepared target to Omarchy 4.6.0..."
  PAGE=progress
  render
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
    frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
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
    frame_line "$WHITE" "[1] Limine — FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Allowed: lowercase letters, numbers, _ and -."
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
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLATION IN PROGRESS"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset}"
    frame_line "$WHITE" "New /boot: ${BOOT_PARTITION:-pending} (${BOOT_FS:-unset}, ${BOOT_SIZE_LABEL})"
    frame_line "$WHITE" "Encrypted root: LUKS2 containing Btrfs"
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
  elif [[ ${PAGE:-welcome} == summary ]]; then
    frame_line "$GREEN" "REVIEW INSTALLATION"
    frame_line "$WHITE" "Partition : ${TARGET_PARTITION:-unset} (${TARGET_SIZE:-?}, current: ${TARGET_FS:-unknown})"
    frame_line "$WHITE" "Boot      : ${BOOT_PARTITION:-pending} (${BOOT_SIZE_LABEL} ${BOOT_FS:-unset})"
    frame_line "$WHITE" "Root      : ${ROOT_SIZE_LABEL} (LUKS2 containing Btrfs)"
    frame_line "$WHITE" "Subvols   : @, @home, @log, @pkg"
    frame_line "$WHITE" "Drive     : ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "Bootloader: ${BOOTLOADER:-unset}"
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset}"
    frame_line "$WHITE" "New /boot: ${BOOT_PARTITION:-pending} (${BOOT_FS:-unset}, ${BOOT_SIZE_LABEL})"
    frame_line "$WHITE" "Root: LUKS2 containing Btrfs"
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot when ready."
    frame_line "$WHITE" "Press Enter to return to the shell; reboot manually."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_rule
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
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
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Protected MBR installation engine is not yet connected."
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
            [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] && break
            STATUS_MESSAGE="Invalid username. Use lowercase letters, numbers, _ or -."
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
            if perform_installation; then
              # The official Omarchy dashboard owns the final reboot prompt.
              exit 0
            else
              PAGE=error
              STATUS_MESSAGE="Installation failed. Review /var/log/omarchy-install.log before rebooting."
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

; then
    die "An NTFS partition exists on this disk. To protect a possible Windows installation, choose GRUB or select another disk."
  fi

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] || die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK")
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))

  # Keep the new boot partition inside the selected partition's old boundaries.
  # The root partition keeps its original start and partition number.
  BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
  BOOT_START=$((BOOT_END - boot_sectors + 1))
  ROOT_END=$((BOOT_START - 1))
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."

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
  [[ -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."

  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}

verify_install_media() {
  PAGE=progress
  STATUS_MESSAGE="Verifying the Omarchy 4.6.0 root image before touching the disk..."
  render
  mkdir -p "$INSTALL_WORK_DIR" /var/log
  chmod 700 "$INSTALL_WORK_DIR"
  if ! /usr/local/bin/omarchy-wait-root-image-verify >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's root-image verification failed. No partitions have been changed. See $INSTALL_LOG."
  fi
}

create_partition_layout() {
  local backup="$INSTALL_WORK_DIR/partition-table.before"
  local actual_line actual_num actual_end actual_root_end
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" || die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$INSTALL_WORK_DIR/mbr.before" bs=512 count=1 status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR boot sector."

  STATUS_MESSAGE="Resizing only $TARGET_PARTITION and creating the new $BOOT_FS /boot partition..."
  render
  if ! parted -s "$TARGET_DISK" unit s resizepart "$TARGET_PART_NUM" "${ROOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    die "Could not safely shorten the selected partition. No filesystem has been formatted."
  fi
  if ! parted -s "$TARGET_DISK" unit s mkpart "$BOOT_PART_KIND" "$BOOT_FS" "${BOOT_START}s" "${BOOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "Could not create the new /boot partition. The original partition table was restored where possible."
  fi

  partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || {
    die "The partition table was written, but the kernel could not reload it. Reboot the live USB before continuing."
  }
  udevadm settle >>"$INSTALL_LOG" 2>&1

  # Resolve the new partition by its exact start sector instead of assuming
  # how parted assigned the MBR partition number.
  actual_line=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v s="${BOOT_START}s" '$2 == s {print $1 ":" $3}')
  [[ -n $actual_line ]] || die "The new /boot partition was not found after the partition-table update."
  IFS=: read -r actual_num actual_end <<<"$actual_line"
  actual_root_end=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $3}')
  [[ $actual_end == "${BOOT_END}s" && $actual_root_end == "${ROOT_END}s" ]] || {
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "The partition editor did not create the exact planned boundaries. The original partition table was restored where possible."
  }

  BOOT_PART_NUM=$actual_num
  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] ||
    die "The new partition device nodes did not appear. Reboot the live USB; do not rerun formatting commands."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  STATUS_MESSAGE="Formatting the new /boot partition and creating the encrypted root..."
  render
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1

  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  fi

  printf '%s' "$PASSWORD" | /usr/local/bin/omarchy-luks-calibrate format "$TARGET_PARTITION" >>"$INSTALL_LOG" 2>&1
  cryptsetup open --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG")
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."

  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$top"
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1
  umount "$top" >>"$INSTALL_LOG" 2>&1

  mkdir -p "$TARGET_MOUNT"
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot"
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  fi
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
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
    }' >"$INSTALL_CONFIG"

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
    }' >"$INSTALL_CREDS"
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS"
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY'
import os
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

# The official pre-mounted Limine routine assumes UEFI. Reuse Omarchy's own
# BIOS installer for the prepared /boot partition instead.
original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=boot_device))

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

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    try:
        if not (target / "usr/bin/grub-install").is_file():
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
            raise RuntimeError("Could not read the ext4 /boot UUID")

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
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        subprocess.run(
            ["arch-chroot", str(target), "grub-mkconfig", "-o", "/boot/grub/grub.cfg"],
            check=True,
        )

        grub_cfg = target / "boot/grub/grub.cfg"
        generated = grub_cfg.read_text()
        if "menuentry 'Omarchy 4.6.0'" not in generated or f"cryptdevice=UUID={luks_uuid}:omarchy_root" not in generated:
            raise RuntimeError("Generated GRUB configuration does not contain the encrypted Omarchy boot entry")
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        # The official Limine BIOS installation remains the recovery path if GRUB fails.
        try:
            subprocess.run(
                ["arch-chroot", str(target), "limine", "bios-install", disk],
                check=True,
            )
            print("GRUB setup failed; restored Omarchy's Limine BIOS boot code as a fallback.")
        except Exception as fallback_error:
            print(f"WARNING: Limine fallback also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER"
}

run_official_install() {
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"

  write_official_runner
  touch "$INSTALL_LOG"
  mkdir -p /run/omarchy-install
  /usr/local/bin/omarchy-install-dashboard \
    "$INSTALL_LOG" "$INSTALL_STATE" -- /usr/bin/python3 "$INSTALL_RUNNER"
}

perform_installation() {
  check_official_runtime
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  verify_install_media
  create_partition_layout
  format_and_mount_target
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH

  STATUS_MESSAGE="Handing the prepared target to Omarchy 4.6.0..."
  PAGE=progress
  render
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
    frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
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
    frame_line "$WHITE" "[1] Limine — FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Allowed: lowercase letters, numbers, _ and -."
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
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$GREEN" "[                              ] 0%"
    frame_line "$WHITE" "Progress will be tied to completed installation stages."
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot the computer."
    frame_line "$WHITE" "Press Enter when you are ready to reboot."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_rule
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
    frame_line "$WHITE" "Do not assume the target is bootable."
    frame_line "$WHITE" "A Limine fallback may have been restored after a GRUB failure."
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
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Protected MBR installation engine is not yet connected."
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
            [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] && break
            STATUS_MESSAGE="Invalid username. Use lowercase letters, numbers, _ or -."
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
            if perform_installation; then
              PAGE=reboot
              STATUS_MESSAGE="Installation complete. The target is ready to boot."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 0
            else
              PAGE=error
              STATUS_MESSAGE="Installation failed. Review /var/log/omarchy-install.log before rebooting."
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

; then
    die "An NTFS partition exists on this disk. To protect a possible Windows installation, choose GRUB or select another disk."
  fi

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] || die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK")
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))
  local first_partition_start
  first_partition_start=$(awk -F: '$1 ~ /^[0-9]+$/ {a=$2; sub(/s$/, "", a); if (min == "" || a < min) min=a} END {print min+0}' <<<"$table")
  (( first_partition_start > 0 )) || die "Could not determine the first partition boundary for MBR backup."
  MBR_BACKUP_SECTORS=$((first_partition_start * TARGET_SECTOR_SIZE / 512))
  (( MBR_BACKUP_SECTORS >= 1 )) || MBR_BACKUP_SECTORS=1

  # Keep the new boot partition inside the selected partition's old boundaries.
  # The root partition keeps its original start and partition number.
  BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
  BOOT_START=$((BOOT_END - boot_sectors + 1))
  ROOT_END=$((BOOT_START - 1))
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."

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
  [[ -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."

  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}

verify_install_media() {
  PAGE=progress
  STATUS_MESSAGE="Verifying the Omarchy 4.6.0 root image before touching the disk..."
  render
  mkdir -p "$INSTALL_WORK_DIR" /var/log
  chmod 700 "$INSTALL_WORK_DIR"
  if ! /usr/local/bin/omarchy-wait-root-image-verify >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's root-image verification failed. No partitions have been changed. See $INSTALL_LOG."
  fi
}

create_partition_layout() {
  local backup="$INSTALL_WORK_DIR/partition-table.before"
  local actual_line actual_num actual_end actual_root_end
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" || die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$INSTALL_WORK_DIR/mbr.before" bs=512 count="$MBR_BACKUP_SECTORS" status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR boot sector."

  STATUS_MESSAGE="Resizing only $TARGET_PARTITION and creating the new $BOOT_FS /boot partition..."
  render
  if ! parted -s "$TARGET_DISK" unit s resizepart "$TARGET_PART_NUM" "${ROOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    die "Could not safely shorten the selected partition. No filesystem has been formatted."
  fi
  if ! parted -s "$TARGET_DISK" unit s mkpart "$BOOT_PART_KIND" "$BOOT_FS" "${BOOT_START}s" "${BOOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "Could not create the new /boot partition. The original partition table was restored where possible."
  fi

  partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || {
    die "The partition table was written, but the kernel could not reload it. Reboot the live USB before continuing."
  }
  udevadm settle >>"$INSTALL_LOG" 2>&1

  # Resolve the new partition by its exact start sector instead of assuming
  # how parted assigned the MBR partition number.
  actual_line=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v s="${BOOT_START}s" '$2 == s {print $1 ":" $3}')
  [[ -n $actual_line ]] || die "The new /boot partition was not found after the partition-table update."
  IFS=: read -r actual_num actual_end <<<"$actual_line"
  actual_root_end=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $3}')
  [[ $actual_end == "${BOOT_END}s" && $actual_root_end == "${ROOT_END}s" ]] || {
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "The partition editor did not create the exact planned boundaries. The original partition table was restored where possible."
  }

  BOOT_PART_NUM=$actual_num
  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] ||
    die "The new partition device nodes did not appear. Reboot the live USB; do not rerun formatting commands."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  STATUS_MESSAGE="Formatting the new /boot partition and creating the encrypted root..."
  render
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1

  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  fi

  printf '%s' "$PASSWORD" | /usr/local/bin/omarchy-luks-calibrate format "$TARGET_PARTITION" >>"$INSTALL_LOG" 2>&1
  cryptsetup open --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG")
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."

  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$top"
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1
  umount "$top" >>"$INSTALL_LOG" 2>&1

  mkdir -p "$TARGET_MOUNT"
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot"
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  fi
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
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
    }' >"$INSTALL_CONFIG"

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
    }' >"$INSTALL_CREDS"
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS"
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY'
import os
import re
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

# The official pre-mounted Limine routine assumes UEFI. Reuse Omarchy's own
# BIOS installer for the prepared /boot partition instead.
original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if bootloader == "GRUB":
        # GRUB will own the MBR; leave the original boot code untouched until
        # the GRUB config and any Windows chainload entry have been validated.
        return
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=boot_device))

phases._install_pre_mounted_limine = install_pre_mounted_limine

if bootloader == "GRUB":
    original_finalize_limine = phases.finalize_limine_boot

    def finalize_limine_for_grub(ctx):
        real_run = subprocess.run

        def run_without_limine_mbr(args, *run_args, **run_kwargs):
            command = args[0] if args else run_kwargs.get("args")
            if (
                isinstance(command, (list, tuple))
                and len(command) >= 3
                and command[0] == "arch-chroot"
                and command[1] == str(ctx.target)
                and command[2] == "limine-install"
            ):
                print("Skipping Limine MBR installation; GRUB was selected.")
                return subprocess.CompletedProcess(command, 0)
            return real_run(*args, *run_args, **run_kwargs)

        subprocess.run = run_without_limine_mbr
        try:
            return original_finalize_limine(ctx)
        finally:
            subprocess.run = real_run

    phases.finalize_limine_boot = finalize_limine_for_grub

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

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    mbr_backup = os.environ["OMARCHY_MBR_BACKUP"]
    disk_fstypes = subprocess.run(
        ["lsblk", "-nrpo", "FSTYPE", disk], capture_output=True, text=True, check=True
    ).stdout.lower().split()
    ntfs_present = any(fs in ("ntfs", "ntfs3") for fs in disk_fstypes)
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
            raise RuntimeError("Could not read the ext4 /boot UUID")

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
        if ntfs_present and not re.search(r"menuentry .*Windows", generated, re.IGNORECASE):
            raise RuntimeError("An NTFS partition exists, but os-prober did not produce a Windows entry; refusing to replace the original MBR boot code")

        subprocess.run(
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        # Preserve the previous MBR boot code if an NTFS/Windows partition is present.
        try:
            if ntfs_present:
                backup_sectors = int(os.environ.get("OMARCHY_MBR_BACKUP_SECTORS", "1"))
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
                print("Restored the original MBR boot code and embedding area to protect the existing boot path.")
            else:
                subprocess.run(
                    ["arch-chroot", str(target), "mkdir", "-p", "/boot/limine"],
                    check=True,
                )
                subprocess.run(
                    ["arch-chroot", str(target), "cp", "/usr/share/limine/limine-bios.sys", "/boot/limine/limine-bios.sys"],
                    check=True,
                )
                subprocess.run(
                    ["arch-chroot", str(target), "limine", "bios-install", disk],
                    check=True,
                )
                phases._write_limine_pacman_hook(
                    target,
                    f"/usr/bin/limine bios-install {disk} && /usr/bin/cp /usr/share/limine/limine-bios.sys /boot/limine/",
                )
                print("GRUB setup failed; installed Omarchy's Limine BIOS boot code as a fallback.")
        except Exception as fallback_error:
            print(f"WARNING: boot-code recovery also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER"
}

run_official_install() {
  export OMARCHY_PATH="/usr/share/omarchy"
  export OMARCHY_INSTALL="/usr/share/omarchy/install"
  if [[ -r /root/omarchy_mirror ]]; then export OMARCHY_MIRROR="$(cat /root/omarchy_mirror)"; fi
  if [[ -r /root/omarchy_iso_ref ]]; then export OMARCHY_ISO_REF="$(cat /root/omarchy_iso_ref)"; fi
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
    export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE OMARCHY_NVIM_PACKAGE
  fi
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"
  export OMARCHY_MBR_BACKUP="$INSTALL_WORK_DIR/mbr.before"
  export OMARCHY_MBR_BACKUP_SECTORS="$MBR_BACKUP_SECTORS"

  write_official_runner
  touch "$INSTALL_LOG"
  mkdir -p /run/omarchy-install
  /usr/local/bin/omarchy-install-dashboard \
    "$INSTALL_LOG" "$INSTALL_STATE" -- /usr/bin/python3 "$INSTALL_RUNNER"
}

perform_installation() {
  check_official_runtime
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  verify_install_media
  create_partition_layout
  format_and_mount_target
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH

  STATUS_MESSAGE="Handing the prepared target to Omarchy 4.6.0..."
  PAGE=progress
  render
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
    frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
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
    frame_line "$WHITE" "[1] Limine — FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Allowed: lowercase letters, numbers, _ and -."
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
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLATION IN PROGRESS"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset}"
    frame_line "$WHITE" "New /boot: ${BOOT_PARTITION:-pending} (${BOOT_FS:-unset}, ${BOOT_SIZE_LABEL})"
    frame_line "$WHITE" "Encrypted root: LUKS2 containing Btrfs"
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
  elif [[ ${PAGE:-welcome} == summary ]]; then
    frame_line "$GREEN" "REVIEW INSTALLATION"
    frame_line "$WHITE" "Partition : ${TARGET_PARTITION:-unset} (${TARGET_SIZE:-?}, current: ${TARGET_FS:-unknown})"
    frame_line "$WHITE" "Boot      : ${BOOT_PARTITION:-pending} (${BOOT_SIZE_LABEL} ${BOOT_FS:-unset})"
    frame_line "$WHITE" "Root      : ${ROOT_SIZE_LABEL} (LUKS2 containing Btrfs)"
    frame_line "$WHITE" "Subvols   : @, @home, @log, @pkg"
    frame_line "$WHITE" "Drive     : ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "Bootloader: ${BOOTLOADER:-unset}"
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$GREEN" "[                              ] 0%"
    frame_line "$WHITE" "Progress will be tied to completed installation stages."
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot the computer."
    frame_line "$WHITE" "Press Enter when you are ready to reboot."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_rule
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
    frame_line "$WHITE" "Do not assume the target is bootable."
    frame_line "$WHITE" "A Limine fallback may have been restored after a GRUB failure."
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
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Protected MBR installation engine is not yet connected."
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
            [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] && break
            STATUS_MESSAGE="Invalid username. Use lowercase letters, numbers, _ or -."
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
            if perform_installation; then
              PAGE=reboot
              STATUS_MESSAGE="Installation complete. The target is ready to boot."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 0
            else
              PAGE=error
              STATUS_MESSAGE="Installation failed. Review /var/log/omarchy-install.log before rebooting."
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

; then
    die "An NTFS partition exists on this disk. To protect a possible Windows installation, choose GRUB or select another disk."
  fi

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] || die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK")
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))

  # Keep the new boot partition inside the selected partition's old boundaries.
  # The root partition keeps its original start and partition number.
  BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
  BOOT_START=$((BOOT_END - boot_sectors + 1))
  ROOT_END=$((BOOT_START - 1))
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."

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
  [[ -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."

  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}

verify_install_media() {
  PAGE=progress
  STATUS_MESSAGE="Verifying the Omarchy 4.6.0 root image before touching the disk..."
  render
  mkdir -p "$INSTALL_WORK_DIR" /var/log
  chmod 700 "$INSTALL_WORK_DIR"
  if ! /usr/local/bin/omarchy-wait-root-image-verify >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's root-image verification failed. No partitions have been changed. See $INSTALL_LOG."
  fi
}

create_partition_layout() {
  local backup="$INSTALL_WORK_DIR/partition-table.before"
  local actual_line actual_num actual_end actual_root_end
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" || die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$INSTALL_WORK_DIR/mbr.before" bs=512 count=1 status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR boot sector."

  STATUS_MESSAGE="Resizing only $TARGET_PARTITION and creating the new $BOOT_FS /boot partition..."
  render
  if ! parted -s "$TARGET_DISK" unit s resizepart "$TARGET_PART_NUM" "${ROOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    die "Could not safely shorten the selected partition. No filesystem has been formatted."
  fi
  if ! parted -s "$TARGET_DISK" unit s mkpart "$BOOT_PART_KIND" "$BOOT_FS" "${BOOT_START}s" "${BOOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "Could not create the new /boot partition. The original partition table was restored where possible."
  fi

  partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || {
    die "The partition table was written, but the kernel could not reload it. Reboot the live USB before continuing."
  }
  udevadm settle >>"$INSTALL_LOG" 2>&1

  # Resolve the new partition by its exact start sector instead of assuming
  # how parted assigned the MBR partition number.
  actual_line=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v s="${BOOT_START}s" '$2 == s {print $1 ":" $3}')
  [[ -n $actual_line ]] || die "The new /boot partition was not found after the partition-table update."
  IFS=: read -r actual_num actual_end <<<"$actual_line"
  actual_root_end=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $3}')
  [[ $actual_end == "${BOOT_END}s" && $actual_root_end == "${ROOT_END}s" ]] || {
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "The partition editor did not create the exact planned boundaries. The original partition table was restored where possible."
  }

  BOOT_PART_NUM=$actual_num
  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] ||
    die "The new partition device nodes did not appear. Reboot the live USB; do not rerun formatting commands."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  STATUS_MESSAGE="Formatting the new /boot partition and creating the encrypted root..."
  render
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1

  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  fi

  printf '%s' "$PASSWORD" | /usr/local/bin/omarchy-luks-calibrate format "$TARGET_PARTITION" >>"$INSTALL_LOG" 2>&1
  cryptsetup open --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG")
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."

  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$top"
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1
  umount "$top" >>"$INSTALL_LOG" 2>&1

  mkdir -p "$TARGET_MOUNT"
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot"
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  fi
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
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
    }' >"$INSTALL_CONFIG"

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
    }' >"$INSTALL_CREDS"
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS"
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY'
import os
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

# The official pre-mounted Limine routine assumes UEFI. Reuse Omarchy's own
# BIOS installer for the prepared /boot partition instead.
original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=boot_device))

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

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    try:
        if not (target / "usr/bin/grub-install").is_file():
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
            raise RuntimeError("Could not read the ext4 /boot UUID")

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
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        subprocess.run(
            ["arch-chroot", str(target), "grub-mkconfig", "-o", "/boot/grub/grub.cfg"],
            check=True,
        )

        grub_cfg = target / "boot/grub/grub.cfg"
        generated = grub_cfg.read_text()
        if "menuentry 'Omarchy 4.6.0'" not in generated or f"cryptdevice=UUID={luks_uuid}:omarchy_root" not in generated:
            raise RuntimeError("Generated GRUB configuration does not contain the encrypted Omarchy boot entry")
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        # The official Limine BIOS installation remains the recovery path if GRUB fails.
        try:
            subprocess.run(
                ["arch-chroot", str(target), "limine", "bios-install", disk],
                check=True,
            )
            print("GRUB setup failed; restored Omarchy's Limine BIOS boot code as a fallback.")
        except Exception as fallback_error:
            print(f"WARNING: Limine fallback also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER"
}

run_official_install() {
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"

  write_official_runner
  touch "$INSTALL_LOG"
  mkdir -p /run/omarchy-install
  /usr/local/bin/omarchy-install-dashboard \
    "$INSTALL_LOG" "$INSTALL_STATE" -- /usr/bin/python3 "$INSTALL_RUNNER"
}

perform_installation() {
  check_official_runtime
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  verify_install_media
  create_partition_layout
  format_and_mount_target
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH

  STATUS_MESSAGE="Handing the prepared target to Omarchy 4.6.0..."
  PAGE=progress
  render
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
    frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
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
    frame_line "$WHITE" "[1] Limine — FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Allowed: lowercase letters, numbers, _ and -."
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
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$GREEN" "[                              ] 0%"
    frame_line "$WHITE" "Progress will be tied to completed installation stages."
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot the computer."
    frame_line "$WHITE" "Press Enter when you are ready to reboot."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_rule
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
    frame_line "$WHITE" "Do not assume the target is bootable."
    frame_line "$WHITE" "A Limine fallback may have been restored after a GRUB failure."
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
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Protected MBR installation engine is not yet connected."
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
            [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] && break
            STATUS_MESSAGE="Invalid username. Use lowercase letters, numbers, _ or -."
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
            if perform_installation; then
              PAGE=reboot
              STATUS_MESSAGE="Installation complete. The target is ready to boot."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 0
            else
              PAGE=error
              STATUS_MESSAGE="Installation failed. Review /var/log/omarchy-install.log before rebooting."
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

; then
    die "An NTFS partition exists on this disk. To protect a possible Windows installation, choose GRUB or select another disk."
  fi

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] || die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK")
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))
  local first_partition_start
  first_partition_start=$(awk -F: '$1 ~ /^[0-9]+$/ {a=$2; sub(/s$/, "", a); if (min == "" || a < min) min=a} END {print min+0}' <<<"$table")
  (( first_partition_start > 0 )) || die "Could not determine the first partition boundary for MBR backup."
  MBR_BACKUP_SECTORS=$((first_partition_start * TARGET_SECTOR_SIZE / 512))
  (( MBR_BACKUP_SECTORS >= 1 )) || MBR_BACKUP_SECTORS=1

  # Keep the new boot partition inside the selected partition's old boundaries.
  # The root partition keeps its original start and partition number.
  BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
  BOOT_START=$((BOOT_END - boot_sectors + 1))
  ROOT_END=$((BOOT_START - 1))
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."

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
  [[ -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."

  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}

verify_install_media() {
  PAGE=progress
  STATUS_MESSAGE="Verifying the Omarchy 4.6.0 root image before touching the disk..."
  render
  mkdir -p "$INSTALL_WORK_DIR" /var/log
  chmod 700 "$INSTALL_WORK_DIR"
  if ! /usr/local/bin/omarchy-wait-root-image-verify >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's root-image verification failed. No partitions have been changed. See $INSTALL_LOG."
  fi
}

create_partition_layout() {
  local backup="$INSTALL_WORK_DIR/partition-table.before"
  local actual_line actual_num actual_end actual_root_end
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" || die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$INSTALL_WORK_DIR/mbr.before" bs=512 count="$MBR_BACKUP_SECTORS" status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR boot sector."

  STATUS_MESSAGE="Resizing only $TARGET_PARTITION and creating the new $BOOT_FS /boot partition..."
  render
  if ! parted -s "$TARGET_DISK" unit s resizepart "$TARGET_PART_NUM" "${ROOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    die "Could not safely shorten the selected partition. No filesystem has been formatted."
  fi
  if ! parted -s "$TARGET_DISK" unit s mkpart "$BOOT_PART_KIND" "$BOOT_FS" "${BOOT_START}s" "${BOOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "Could not create the new /boot partition. The original partition table was restored where possible."
  fi

  partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || {
    die "The partition table was written, but the kernel could not reload it. Reboot the live USB before continuing."
  }
  udevadm settle >>"$INSTALL_LOG" 2>&1

  # Resolve the new partition by its exact start sector instead of assuming
  # how parted assigned the MBR partition number.
  actual_line=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v s="${BOOT_START}s" '$2 == s {print $1 ":" $3}')
  [[ -n $actual_line ]] || die "The new /boot partition was not found after the partition-table update."
  IFS=: read -r actual_num actual_end <<<"$actual_line"
  actual_root_end=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $3}')
  [[ $actual_end == "${BOOT_END}s" && $actual_root_end == "${ROOT_END}s" ]] || {
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "The partition editor did not create the exact planned boundaries. The original partition table was restored where possible."
  }

  BOOT_PART_NUM=$actual_num
  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] ||
    die "The new partition device nodes did not appear. Reboot the live USB; do not rerun formatting commands."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  STATUS_MESSAGE="Formatting the new /boot partition and creating the encrypted root..."
  render
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1

  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  fi

  printf '%s' "$PASSWORD" | /usr/local/bin/omarchy-luks-calibrate format "$TARGET_PARTITION" >>"$INSTALL_LOG" 2>&1
  cryptsetup open --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG")
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."

  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$top"
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1
  umount "$top" >>"$INSTALL_LOG" 2>&1

  mkdir -p "$TARGET_MOUNT"
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot"
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  fi
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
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
    }' >"$INSTALL_CONFIG"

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
    }' >"$INSTALL_CREDS"
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS"
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY'
import os
import re
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

# The official pre-mounted Limine routine assumes UEFI. Reuse Omarchy's own
# BIOS installer for the prepared /boot partition instead.
original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if bootloader == "GRUB":
        # GRUB will own the MBR; leave the original boot code untouched until
        # the GRUB config and any Windows chainload entry have been validated.
        return
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=boot_device))

phases._install_pre_mounted_limine = install_pre_mounted_limine

if bootloader == "GRUB":
    original_finalize_limine = phases.finalize_limine_boot

    def finalize_limine_for_grub(ctx):
        real_run = subprocess.run

        def run_without_limine_mbr(args, *run_args, **run_kwargs):
            command = args[0] if args else run_kwargs.get("args")
            if (
                isinstance(command, (list, tuple))
                and len(command) >= 3
                and command[0] == "arch-chroot"
                and command[1] == str(ctx.target)
                and command[2] == "limine-install"
            ):
                print("Skipping Limine MBR installation; GRUB was selected.")
                return subprocess.CompletedProcess(command, 0)
            return real_run(*args, *run_args, **run_kwargs)

        subprocess.run = run_without_limine_mbr
        try:
            return original_finalize_limine(ctx)
        finally:
            subprocess.run = real_run

    phases.finalize_limine_boot = finalize_limine_for_grub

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

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    mbr_backup = os.environ["OMARCHY_MBR_BACKUP"]
    disk_fstypes = subprocess.run(
        ["lsblk", "-nrpo", "FSTYPE", disk], capture_output=True, text=True, check=True
    ).stdout.lower().split()
    ntfs_present = any(fs in ("ntfs", "ntfs3") for fs in disk_fstypes)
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
            raise RuntimeError("Could not read the ext4 /boot UUID")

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
        if ntfs_present and not re.search(r"menuentry .*Windows", generated, re.IGNORECASE):
            raise RuntimeError("An NTFS partition exists, but os-prober did not produce a Windows entry; refusing to replace the original MBR boot code")

        subprocess.run(
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        # Preserve the previous MBR boot code if an NTFS/Windows partition is present.
        try:
            if ntfs_present:
                backup_sectors = int(os.environ.get("OMARCHY_MBR_BACKUP_SECTORS", "1"))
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
                print("Restored the original MBR boot code and embedding area to protect the existing boot path.")
            else:
                subprocess.run(
                    ["arch-chroot", str(target), "mkdir", "-p", "/boot/limine"],
                    check=True,
                )
                subprocess.run(
                    ["arch-chroot", str(target), "cp", "/usr/share/limine/limine-bios.sys", "/boot/limine/limine-bios.sys"],
                    check=True,
                )
                subprocess.run(
                    ["arch-chroot", str(target), "limine", "bios-install", disk],
                    check=True,
                )
                phases._write_limine_pacman_hook(
                    target,
                    f"/usr/bin/limine bios-install {disk} && /usr/bin/cp /usr/share/limine/limine-bios.sys /boot/limine/",
                )
                print("GRUB setup failed; installed Omarchy's Limine BIOS boot code as a fallback.")
        except Exception as fallback_error:
            print(f"WARNING: boot-code recovery also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER"
}

run_official_install() {
  export OMARCHY_PATH="/usr/share/omarchy"
  export OMARCHY_INSTALL="/usr/share/omarchy/install"
  if [[ -r /root/omarchy_mirror ]]; then export OMARCHY_MIRROR="$(cat /root/omarchy_mirror)"; fi
  if [[ -r /root/omarchy_iso_ref ]]; then export OMARCHY_ISO_REF="$(cat /root/omarchy_iso_ref)"; fi
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
    export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE OMARCHY_NVIM_PACKAGE
  fi
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"
  export OMARCHY_MBR_BACKUP="$INSTALL_WORK_DIR/mbr.before"
  export OMARCHY_MBR_BACKUP_SECTORS="$MBR_BACKUP_SECTORS"

  write_official_runner
  touch "$INSTALL_LOG"
  mkdir -p /run/omarchy-install
  /usr/local/bin/omarchy-install-dashboard \
    "$INSTALL_LOG" "$INSTALL_STATE" -- /usr/bin/python3 "$INSTALL_RUNNER"
}

perform_installation() {
  check_official_runtime
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  verify_install_media
  create_partition_layout
  format_and_mount_target
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH

  STATUS_MESSAGE="Handing the prepared target to Omarchy 4.6.0..."
  PAGE=progress
  render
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
    frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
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
    frame_line "$WHITE" "[1] Limine — FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Allowed: lowercase letters, numbers, _ and -."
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
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLATION IN PROGRESS"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset}"
    frame_line "$WHITE" "New /boot: ${BOOT_PARTITION:-pending} (${BOOT_FS:-unset}, ${BOOT_SIZE_LABEL})"
    frame_line "$WHITE" "Encrypted root: LUKS2 containing Btrfs"
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
  elif [[ ${PAGE:-welcome} == summary ]]; then
    frame_line "$GREEN" "REVIEW INSTALLATION"
    frame_line "$WHITE" "Partition : ${TARGET_PARTITION:-unset} (${TARGET_SIZE:-?}, current: ${TARGET_FS:-unknown})"
    frame_line "$WHITE" "Boot      : ${BOOT_PARTITION:-pending} (${BOOT_SIZE_LABEL} ${BOOT_FS:-unset})"
    frame_line "$WHITE" "Root      : ${ROOT_SIZE_LABEL} (LUKS2 containing Btrfs)"
    frame_line "$WHITE" "Subvols   : @, @home, @log, @pkg"
    frame_line "$WHITE" "Drive     : ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "Bootloader: ${BOOTLOADER:-unset}"
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset}"
    frame_line "$WHITE" "New /boot: ${BOOT_PARTITION:-pending} (${BOOT_FS:-unset}, ${BOOT_SIZE_LABEL})"
    frame_line "$WHITE" "Root: LUKS2 containing Btrfs"
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot when ready."
    frame_line "$WHITE" "Press Enter to return to the shell; reboot manually."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_rule
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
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
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Protected MBR installation engine is not yet connected."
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
            [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] && break
            STATUS_MESSAGE="Invalid username. Use lowercase letters, numbers, _ or -."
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
            if perform_installation; then
              PAGE=reboot
              STATUS_MESSAGE="Installation complete. The target is ready to boot."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 0
            else
              PAGE=error
              STATUS_MESSAGE="Installation failed. Review /var/log/omarchy-install.log before rebooting."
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

; then
    die "An NTFS partition exists on this disk. To protect a possible Windows installation, choose GRUB or select another disk."
  fi

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] || die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK")
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))

  # Keep the new boot partition inside the selected partition's old boundaries.
  # The root partition keeps its original start and partition number.
  BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
  BOOT_START=$((BOOT_END - boot_sectors + 1))
  ROOT_END=$((BOOT_START - 1))
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."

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
  [[ -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."

  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}

verify_install_media() {
  PAGE=progress
  STATUS_MESSAGE="Verifying the Omarchy 4.6.0 root image before touching the disk..."
  render
  mkdir -p "$INSTALL_WORK_DIR" /var/log
  chmod 700 "$INSTALL_WORK_DIR"
  if ! /usr/local/bin/omarchy-wait-root-image-verify >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's root-image verification failed. No partitions have been changed. See $INSTALL_LOG."
  fi
}

create_partition_layout() {
  local backup="$INSTALL_WORK_DIR/partition-table.before"
  local actual_line actual_num actual_end actual_root_end
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" || die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$INSTALL_WORK_DIR/mbr.before" bs=512 count=1 status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR boot sector."

  STATUS_MESSAGE="Resizing only $TARGET_PARTITION and creating the new $BOOT_FS /boot partition..."
  render
  if ! parted -s "$TARGET_DISK" unit s resizepart "$TARGET_PART_NUM" "${ROOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    die "Could not safely shorten the selected partition. No filesystem has been formatted."
  fi
  if ! parted -s "$TARGET_DISK" unit s mkpart "$BOOT_PART_KIND" "$BOOT_FS" "${BOOT_START}s" "${BOOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "Could not create the new /boot partition. The original partition table was restored where possible."
  fi

  partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || {
    die "The partition table was written, but the kernel could not reload it. Reboot the live USB before continuing."
  }
  udevadm settle >>"$INSTALL_LOG" 2>&1

  # Resolve the new partition by its exact start sector instead of assuming
  # how parted assigned the MBR partition number.
  actual_line=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v s="${BOOT_START}s" '$2 == s {print $1 ":" $3}')
  [[ -n $actual_line ]] || die "The new /boot partition was not found after the partition-table update."
  IFS=: read -r actual_num actual_end <<<"$actual_line"
  actual_root_end=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $3}')
  [[ $actual_end == "${BOOT_END}s" && $actual_root_end == "${ROOT_END}s" ]] || {
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "The partition editor did not create the exact planned boundaries. The original partition table was restored where possible."
  }

  BOOT_PART_NUM=$actual_num
  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] ||
    die "The new partition device nodes did not appear. Reboot the live USB; do not rerun formatting commands."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  STATUS_MESSAGE="Formatting the new /boot partition and creating the encrypted root..."
  render
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1

  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  fi

  printf '%s' "$PASSWORD" | /usr/local/bin/omarchy-luks-calibrate format "$TARGET_PARTITION" >>"$INSTALL_LOG" 2>&1
  cryptsetup open --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG")
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."

  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$top"
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1
  umount "$top" >>"$INSTALL_LOG" 2>&1

  mkdir -p "$TARGET_MOUNT"
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot"
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  fi
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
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
    }' >"$INSTALL_CONFIG"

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
    }' >"$INSTALL_CREDS"
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS"
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY'
import os
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

# The official pre-mounted Limine routine assumes UEFI. Reuse Omarchy's own
# BIOS installer for the prepared /boot partition instead.
original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=boot_device))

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

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    try:
        if not (target / "usr/bin/grub-install").is_file():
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
            raise RuntimeError("Could not read the ext4 /boot UUID")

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
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        subprocess.run(
            ["arch-chroot", str(target), "grub-mkconfig", "-o", "/boot/grub/grub.cfg"],
            check=True,
        )

        grub_cfg = target / "boot/grub/grub.cfg"
        generated = grub_cfg.read_text()
        if "menuentry 'Omarchy 4.6.0'" not in generated or f"cryptdevice=UUID={luks_uuid}:omarchy_root" not in generated:
            raise RuntimeError("Generated GRUB configuration does not contain the encrypted Omarchy boot entry")
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        # The official Limine BIOS installation remains the recovery path if GRUB fails.
        try:
            subprocess.run(
                ["arch-chroot", str(target), "limine", "bios-install", disk],
                check=True,
            )
            print("GRUB setup failed; restored Omarchy's Limine BIOS boot code as a fallback.")
        except Exception as fallback_error:
            print(f"WARNING: Limine fallback also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER"
}

run_official_install() {
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"

  write_official_runner
  touch "$INSTALL_LOG"
  mkdir -p /run/omarchy-install
  /usr/local/bin/omarchy-install-dashboard \
    "$INSTALL_LOG" "$INSTALL_STATE" -- /usr/bin/python3 "$INSTALL_RUNNER"
}

perform_installation() {
  check_official_runtime
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  verify_install_media
  create_partition_layout
  format_and_mount_target
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH

  STATUS_MESSAGE="Handing the prepared target to Omarchy 4.6.0..."
  PAGE=progress
  render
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
    frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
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
    frame_line "$WHITE" "[1] Limine — FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Allowed: lowercase letters, numbers, _ and -."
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
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$GREEN" "[                              ] 0%"
    frame_line "$WHITE" "Progress will be tied to completed installation stages."
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot the computer."
    frame_line "$WHITE" "Press Enter when you are ready to reboot."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_rule
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
    frame_line "$WHITE" "Do not assume the target is bootable."
    frame_line "$WHITE" "A Limine fallback may have been restored after a GRUB failure."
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
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Protected MBR installation engine is not yet connected."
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
            [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] && break
            STATUS_MESSAGE="Invalid username. Use lowercase letters, numbers, _ or -."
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
            if perform_installation; then
              PAGE=reboot
              STATUS_MESSAGE="Installation complete. The target is ready to boot."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 0
            else
              PAGE=error
              STATUS_MESSAGE="Installation failed. Review /var/log/omarchy-install.log before rebooting."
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

; then
    die "An NTFS partition exists on this disk. To protect a possible Windows installation, choose GRUB or select another disk."
  fi

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] || die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK")
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))
  local first_partition_start
  first_partition_start=$(awk -F: '$1 ~ /^[0-9]+$/ {a=$2; sub(/s$/, "", a); if (min == "" || a < min) min=a} END {print min+0}' <<<"$table")
  (( first_partition_start > 0 )) || die "Could not determine the first partition boundary for MBR backup."
  MBR_BACKUP_SECTORS=$((first_partition_start * TARGET_SECTOR_SIZE / 512))
  (( MBR_BACKUP_SECTORS >= 1 )) || MBR_BACKUP_SECTORS=1

  # Keep the new boot partition inside the selected partition's old boundaries.
  # The root partition keeps its original start and partition number.
  BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
  BOOT_START=$((BOOT_END - boot_sectors + 1))
  ROOT_END=$((BOOT_START - 1))
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."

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
  [[ -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."

  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}

verify_install_media() {
  PAGE=progress
  STATUS_MESSAGE="Verifying the Omarchy 4.6.0 root image before touching the disk..."
  render
  mkdir -p "$INSTALL_WORK_DIR" /var/log
  chmod 700 "$INSTALL_WORK_DIR"
  if ! /usr/local/bin/omarchy-wait-root-image-verify >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's root-image verification failed. No partitions have been changed. See $INSTALL_LOG."
  fi
}

create_partition_layout() {
  local backup="$INSTALL_WORK_DIR/partition-table.before"
  local actual_line actual_num actual_end actual_root_end
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" || die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$INSTALL_WORK_DIR/mbr.before" bs=512 count="$MBR_BACKUP_SECTORS" status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR boot sector."

  STATUS_MESSAGE="Resizing only $TARGET_PARTITION and creating the new $BOOT_FS /boot partition..."
  render
  if ! parted -s "$TARGET_DISK" unit s resizepart "$TARGET_PART_NUM" "${ROOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    die "Could not safely shorten the selected partition. No filesystem has been formatted."
  fi
  if ! parted -s "$TARGET_DISK" unit s mkpart "$BOOT_PART_KIND" "$BOOT_FS" "${BOOT_START}s" "${BOOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "Could not create the new /boot partition. The original partition table was restored where possible."
  fi

  partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || {
    die "The partition table was written, but the kernel could not reload it. Reboot the live USB before continuing."
  }
  udevadm settle >>"$INSTALL_LOG" 2>&1

  # Resolve the new partition by its exact start sector instead of assuming
  # how parted assigned the MBR partition number.
  actual_line=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v s="${BOOT_START}s" '$2 == s {print $1 ":" $3}')
  [[ -n $actual_line ]] || die "The new /boot partition was not found after the partition-table update."
  IFS=: read -r actual_num actual_end <<<"$actual_line"
  actual_root_end=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $3}')
  [[ $actual_end == "${BOOT_END}s" && $actual_root_end == "${ROOT_END}s" ]] || {
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "The partition editor did not create the exact planned boundaries. The original partition table was restored where possible."
  }

  BOOT_PART_NUM=$actual_num
  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] ||
    die "The new partition device nodes did not appear. Reboot the live USB; do not rerun formatting commands."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  STATUS_MESSAGE="Formatting the new /boot partition and creating the encrypted root..."
  render
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1

  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  fi

  printf '%s' "$PASSWORD" | /usr/local/bin/omarchy-luks-calibrate format "$TARGET_PARTITION" >>"$INSTALL_LOG" 2>&1
  cryptsetup open --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG")
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."

  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$top"
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1
  umount "$top" >>"$INSTALL_LOG" 2>&1

  mkdir -p "$TARGET_MOUNT"
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot"
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  fi
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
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
    }' >"$INSTALL_CONFIG"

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
    }' >"$INSTALL_CREDS"
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS"
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY'
import os
import re
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

# The official pre-mounted Limine routine assumes UEFI. Reuse Omarchy's own
# BIOS installer for the prepared /boot partition instead.
original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if bootloader == "GRUB":
        # GRUB will own the MBR; leave the original boot code untouched until
        # the GRUB config and any Windows chainload entry have been validated.
        return
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=boot_device))

phases._install_pre_mounted_limine = install_pre_mounted_limine

if bootloader == "GRUB":
    original_finalize_limine = phases.finalize_limine_boot

    def finalize_limine_for_grub(ctx):
        real_run = subprocess.run

        def run_without_limine_mbr(args, *run_args, **run_kwargs):
            command = args[0] if args else run_kwargs.get("args")
            if (
                isinstance(command, (list, tuple))
                and len(command) >= 3
                and command[0] == "arch-chroot"
                and command[1] == str(ctx.target)
                and command[2] == "limine-install"
            ):
                print("Skipping Limine MBR installation; GRUB was selected.")
                return subprocess.CompletedProcess(command, 0)
            return real_run(*args, *run_args, **run_kwargs)

        subprocess.run = run_without_limine_mbr
        try:
            return original_finalize_limine(ctx)
        finally:
            subprocess.run = real_run

    phases.finalize_limine_boot = finalize_limine_for_grub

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

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    mbr_backup = os.environ["OMARCHY_MBR_BACKUP"]
    disk_fstypes = subprocess.run(
        ["lsblk", "-nrpo", "FSTYPE", disk], capture_output=True, text=True, check=True
    ).stdout.lower().split()
    ntfs_present = any(fs in ("ntfs", "ntfs3") for fs in disk_fstypes)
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
            raise RuntimeError("Could not read the ext4 /boot UUID")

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
        if ntfs_present and not re.search(r"menuentry .*Windows", generated, re.IGNORECASE):
            raise RuntimeError("An NTFS partition exists, but os-prober did not produce a Windows entry; refusing to replace the original MBR boot code")

        subprocess.run(
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        # Preserve the previous MBR boot code if an NTFS/Windows partition is present.
        try:
            if ntfs_present:
                backup_sectors = int(os.environ.get("OMARCHY_MBR_BACKUP_SECTORS", "1"))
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
                print("Restored the original MBR boot code and embedding area to protect the existing boot path.")
            else:
                subprocess.run(
                    ["arch-chroot", str(target), "mkdir", "-p", "/boot/limine"],
                    check=True,
                )
                subprocess.run(
                    ["arch-chroot", str(target), "cp", "/usr/share/limine/limine-bios.sys", "/boot/limine/limine-bios.sys"],
                    check=True,
                )
                subprocess.run(
                    ["arch-chroot", str(target), "limine", "bios-install", disk],
                    check=True,
                )
                phases._write_limine_pacman_hook(
                    target,
                    f"/usr/bin/limine bios-install {disk} && /usr/bin/cp /usr/share/limine/limine-bios.sys /boot/limine/",
                )
                print("GRUB setup failed; installed Omarchy's Limine BIOS boot code as a fallback.")
        except Exception as fallback_error:
            print(f"WARNING: boot-code recovery also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER"
}

run_official_install() {
  export OMARCHY_PATH="/usr/share/omarchy"
  export OMARCHY_INSTALL="/usr/share/omarchy/install"
  if [[ -r /root/omarchy_mirror ]]; then export OMARCHY_MIRROR="$(cat /root/omarchy_mirror)"; fi
  if [[ -r /root/omarchy_iso_ref ]]; then export OMARCHY_ISO_REF="$(cat /root/omarchy_iso_ref)"; fi
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
    export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE OMARCHY_NVIM_PACKAGE
  fi
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"
  export OMARCHY_MBR_BACKUP="$INSTALL_WORK_DIR/mbr.before"
  export OMARCHY_MBR_BACKUP_SECTORS="$MBR_BACKUP_SECTORS"

  write_official_runner
  touch "$INSTALL_LOG"
  mkdir -p /run/omarchy-install
  /usr/local/bin/omarchy-install-dashboard \
    "$INSTALL_LOG" "$INSTALL_STATE" -- /usr/bin/python3 "$INSTALL_RUNNER"
}

perform_installation() {
  check_official_runtime
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  verify_install_media
  create_partition_layout
  format_and_mount_target
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH

  STATUS_MESSAGE="Handing the prepared target to Omarchy 4.6.0..."
  PAGE=progress
  render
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
    frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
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
    frame_line "$WHITE" "[1] Limine — FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Allowed: lowercase letters, numbers, _ and -."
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
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLATION IN PROGRESS"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset}"
    frame_line "$WHITE" "New /boot: ${BOOT_PARTITION:-pending} (${BOOT_FS:-unset}, ${BOOT_SIZE_LABEL})"
    frame_line "$WHITE" "Encrypted root: LUKS2 containing Btrfs"
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
  elif [[ ${PAGE:-welcome} == summary ]]; then
    frame_line "$GREEN" "REVIEW INSTALLATION"
    frame_line "$WHITE" "Partition : ${TARGET_PARTITION:-unset} (${TARGET_SIZE:-?}, current: ${TARGET_FS:-unknown})"
    frame_line "$WHITE" "Boot      : ${BOOT_PARTITION:-pending} (${BOOT_SIZE_LABEL} ${BOOT_FS:-unset})"
    frame_line "$WHITE" "Root      : ${ROOT_SIZE_LABEL} (LUKS2 containing Btrfs)"
    frame_line "$WHITE" "Subvols   : @, @home, @log, @pkg"
    frame_line "$WHITE" "Drive     : ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "Bootloader: ${BOOTLOADER:-unset}"
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$GREEN" "[                              ] 0%"
    frame_line "$WHITE" "Progress will be tied to completed installation stages."
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot the computer."
    frame_line "$WHITE" "Press Enter when you are ready to reboot."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_rule
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
    frame_line "$WHITE" "Do not assume the target is bootable."
    frame_line "$WHITE" "A Limine fallback may have been restored after a GRUB failure."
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
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Protected MBR installation engine is not yet connected."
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
            [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] && break
            STATUS_MESSAGE="Invalid username. Use lowercase letters, numbers, _ or -."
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
            if perform_installation; then
              PAGE=reboot
              STATUS_MESSAGE="Installation complete. The target is ready to boot."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 0
            else
              PAGE=error
              STATUS_MESSAGE="Installation failed. Review /var/log/omarchy-install.log before rebooting."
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

; then
    die "An NTFS partition exists on this disk. To protect a possible Windows installation, choose GRUB or select another disk."
  fi

  if findmnt -rn -S "$TARGET_PARTITION" >/dev/null 2>&1; then
    die "$TARGET_PARTITION is mounted. Unmount it before installing."
  fi
  if lsblk -nrpo MOUNTPOINT "$TARGET_PARTITION" 2>/dev/null | grep -q '[^[:space:]]'; then
    die "$TARGET_PARTITION or one of its child devices is mounted."
  fi
  if swapon --noheadings --show=NAME 2>/dev/null | awk '{$1=$1;print}' | grep -Fxq "$TARGET_PARTITION"; then
    die "$TARGET_PARTITION is active swap. Disable it before installing."
  fi
  [[ $(lsblk -nrpo NAME "$TARGET_PARTITION" 2>/dev/null | wc -l) -eq 1 ]] || die "$TARGET_PARTITION has child devices (such as LVM, RAID or an open encryption mapping). Refusing to alter it."

  TARGET_PART_NUM=$(lsblk -dnro PARTN "$TARGET_PARTITION" 2>/dev/null | head -n1)
  [[ $TARGET_PART_NUM =~ ^[0-9]+$ ]] || die "Could not read the selected partition number."
  table=$(parted -m -s "$TARGET_DISK" unit s print 2>/dev/null) || die "Could not read the MBR partition table with parted."
  target_line=$(awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $2 ":" $3}' <<<"$table")
  [[ -n $target_line ]] || die "The selected partition was not found in the disk's partition table."
  IFS=: read -r TARGET_START TARGET_END <<<"$target_line"
  TARGET_START=${TARGET_START%s}
  TARGET_END=${TARGET_END%s}
  [[ $TARGET_START =~ ^[0-9]+$ && $TARGET_END =~ ^[0-9]+$ ]] || die "Could not read the selected partition's sector boundaries."

  TARGET_SECTOR_SIZE=$(blockdev --getss "$TARGET_DISK")
  (( TARGET_SECTOR_SIZE > 0 && 1048576 % TARGET_SECTOR_SIZE == 0 && BOOT_SIZE_BYTES % TARGET_SECTOR_SIZE == 0 )) ||
    die "The disk's logical sector size is not supported by the aligned 2 GiB boot-partition layout."
  alignment_sectors=$((1048576 / TARGET_SECTOR_SIZE))
  boot_sectors=$((BOOT_SIZE_BYTES / TARGET_SECTOR_SIZE))

  # Keep the new boot partition inside the selected partition's old boundaries.
  # The root partition keeps its original start and partition number.
  BOOT_END=$(( (TARGET_END + 1) / alignment_sectors * alignment_sectors - 1 ))
  BOOT_START=$((BOOT_END - boot_sectors + 1))
  ROOT_END=$((BOOT_START - 1))
  root_sectors=$((ROOT_END - TARGET_START + 1))
  root_bytes=$((root_sectors * TARGET_SECTOR_SIZE))
  (( root_bytes >= 30 * 1024 * 1024 * 1024 )) ||
    die "The selected partition is too small. Omarchy needs at least 30 GiB for encrypted root plus a separate 2 GiB /boot."

  overlap=$(awk -F: -v n="$TARGET_PART_NUM" -v s="$BOOT_START" -v e="$BOOT_END" '
    $1 ~ /^[0-9]+$/ && $1 != n {
      a=$2; b=$3; sub(/s$/, "", a); sub(/s$/, "", b);
      if (a <= e && b >= s) found=1
    }
    END { print found+0 }
  ' <<<"$table")
  [[ $overlap == "0" ]] || die "The proposed /boot area overlaps another partition. No disk changes have been made."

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
  [[ -n $BOOT_PART_NUM ]] || die "Could not reserve an MBR partition-table entry for /boot."

  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  ROOT_SIZE_LABEL=$(awk -v b="$root_bytes" 'BEGIN {printf "%.1f GiB", b/1024/1024/1024}')
}

verify_install_media() {
  PAGE=progress
  STATUS_MESSAGE="Verifying the Omarchy 4.6.0 root image before touching the disk..."
  render
  mkdir -p "$INSTALL_WORK_DIR" /var/log
  chmod 700 "$INSTALL_WORK_DIR"
  if ! /usr/local/bin/omarchy-wait-root-image-verify >>"$INSTALL_LOG" 2>&1; then
    die "Omarchy's root-image verification failed. No partitions have been changed. See $INSTALL_LOG."
  fi
}

create_partition_layout() {
  local backup="$INSTALL_WORK_DIR/partition-table.before"
  local actual_line actual_num actual_end actual_root_end
  sfdisk --dump "$TARGET_DISK" >"$backup" 2>>"$INSTALL_LOG" || die "Could not back up the MBR partition table."
  dd if="$TARGET_DISK" of="$INSTALL_WORK_DIR/mbr.before" bs=512 count=1 status=none 2>>"$INSTALL_LOG" ||
    die "Could not back up the MBR boot sector."

  STATUS_MESSAGE="Resizing only $TARGET_PARTITION and creating the new $BOOT_FS /boot partition..."
  render
  if ! parted -s "$TARGET_DISK" unit s resizepart "$TARGET_PART_NUM" "${ROOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    die "Could not safely shorten the selected partition. No filesystem has been formatted."
  fi
  if ! parted -s "$TARGET_DISK" unit s mkpart "$BOOT_PART_KIND" "$BOOT_FS" "${BOOT_START}s" "${BOOT_END}s" >>"$INSTALL_LOG" 2>&1; then
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "Could not create the new /boot partition. The original partition table was restored where possible."
  fi

  partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || {
    die "The partition table was written, but the kernel could not reload it. Reboot the live USB before continuing."
  }
  udevadm settle >>"$INSTALL_LOG" 2>&1

  # Resolve the new partition by its exact start sector instead of assuming
  # how parted assigned the MBR partition number.
  actual_line=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v s="${BOOT_START}s" '$2 == s {print $1 ":" $3}')
  [[ -n $actual_line ]] || die "The new /boot partition was not found after the partition-table update."
  IFS=: read -r actual_num actual_end <<<"$actual_line"
  actual_root_end=$(parted -m -s "$TARGET_DISK" unit s print 2>>"$INSTALL_LOG" |
    awk -F: -v n="$TARGET_PART_NUM" '$1 == n {print $3}')
  [[ $actual_end == "${BOOT_END}s" && $actual_root_end == "${ROOT_END}s" ]] || {
    sfdisk --force "$TARGET_DISK" <"$backup" >>"$INSTALL_LOG" 2>&1 || true
    partprobe "$TARGET_DISK" >>"$INSTALL_LOG" 2>&1 || true
    udevadm settle >>"$INSTALL_LOG" 2>&1 || true
    die "The partition editor did not create the exact planned boundaries. The original partition table was restored where possible."
  }

  BOOT_PART_NUM=$actual_num
  if [[ $TARGET_DISK =~ [0-9]$ ]]; then
    BOOT_PARTITION="${TARGET_DISK}p${BOOT_PART_NUM}"
  else
    BOOT_PARTITION="${TARGET_DISK}${BOOT_PART_NUM}"
  fi
  [[ -b $TARGET_PARTITION && -b $BOOT_PARTITION ]] ||
    die "The new partition device nodes did not appear. Reboot the live USB; do not rerun formatting commands."
}
format_and_mount_target() {
  local top="/run/omarchy-mbr-installer/btrfs-top"
  STATUS_MESSAGE="Formatting the new /boot partition and creating the encrypted root..."
  render
  wipefs -af "$TARGET_PARTITION" "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1

  if [[ $BOOT_FS == "FAT32" ]]; then
    mkfs.fat -F 32 -n OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  else
    mkfs.ext4 -F -L OMARCHY_BOOT "$BOOT_PARTITION" >>"$INSTALL_LOG" 2>&1
  fi

  printf '%s' "$PASSWORD" | /usr/local/bin/omarchy-luks-calibrate format "$TARGET_PARTITION" >>"$INSTALL_LOG" 2>&1
  cryptsetup open --persistent --allow-discards --perf-no_read_workqueue "$TARGET_PARTITION" omarchy_root >>"$INSTALL_LOG" 2>&1
  LUKS_UUID=$(cryptsetup luksUUID "$TARGET_PARTITION" 2>>"$INSTALL_LOG")
  [[ -n $LUKS_UUID ]] || die "Could not read the new LUKS UUID."

  mkfs.btrfs -f -K -L omarchy_root "$ROOT_MAPPER" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$top"
  mount -o subvolid=5 "$ROOT_MAPPER" "$top" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@home" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@log" >>"$INSTALL_LOG" 2>&1
  btrfs subvolume create "$top/@pkg" >>"$INSTALL_LOG" 2>&1
  umount "$top" >>"$INSTALL_LOG" 2>&1

  mkdir -p "$TARGET_MOUNT"
  mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_MAPPER" "$TARGET_MOUNT" >>"$INSTALL_LOG" 2>&1
  mkdir -p "$TARGET_MOUNT/home" "$TARGET_MOUNT/var/log" "$TARGET_MOUNT/var/cache/pacman/pkg" "$TARGET_MOUNT/boot"
  mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_MAPPER" "$TARGET_MOUNT/home" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@log "$ROOT_MAPPER" "$TARGET_MOUNT/var/log" >>"$INSTALL_LOG" 2>&1
  mount -o noatime,compress=zstd:1,subvol=@pkg "$ROOT_MAPPER" "$TARGET_MOUNT/var/cache/pacman/pkg" >>"$INSTALL_LOG" 2>&1
  if [[ $BOOT_FS == "FAT32" ]]; then
    mount -t vfat "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  else
    mount -t ext4 "$BOOT_PARTITION" "$TARGET_MOUNT/boot" >>"$INSTALL_LOG" 2>&1
  fi
}
write_official_install_config() {
  local runtime_package="omarchy" settings_package="omarchy-settings"
  if [[ -r /usr/share/omarchy-iso/package-targets ]]; then
    # shellcheck disable=SC1091
    source /usr/share/omarchy-iso/package-targets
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
    }' >"$INSTALL_CONFIG"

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
    }' >"$INSTALL_CREDS"
  chmod 600 "$INSTALL_CONFIG" "$INSTALL_CREDS"
}

write_official_runner() {
  cat >"$INSTALL_RUNNER" <<'PY'
import os
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace

os.chdir("/usr/share/omarchy-iso")
sys.path.insert(0, "/usr/share/omarchy-iso")

import orchestrator.phases_impl as phases
from orchestrator import archinstall_adapter as arch

bootloader = os.environ.get("OMARCHY_CUSTOM_BOOTLOADER", "Limine")
target = Path("/mnt")

# The official pre-mounted Limine routine assumes UEFI. Reuse Omarchy's own
# BIOS installer for the prepared /boot partition instead.
original_pre_mounted_limine = phases._install_pre_mounted_limine

def install_pre_mounted_limine(ctx):
    if arch.has_uefi():
        return original_pre_mounted_limine(ctx)
    storage = phases._storage_intent(ctx)
    boot_device = storage.get("esp_device")
    if not boot_device:
        raise RuntimeError("protected BIOS install has no /boot device")
    phases._install_limine_bios(ctx, SimpleNamespace(safe_dev_path=boot_device))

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

import orchestrator.main as installer_main

result = installer_main.main()
if result != 0:
    raise SystemExit(result)

if bootloader == "GRUB":
    disk = os.environ["OMARCHY_TARGET_DISK"]
    boot_partition = os.environ["OMARCHY_BOOT_PARTITION"]
    luks_uuid = os.environ["OMARCHY_LUKS_UUID"]
    try:
        if not (target / "usr/bin/grub-install").is_file():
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
            raise RuntimeError("Could not read the ext4 /boot UUID")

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
            ["arch-chroot", str(target), "grub-install", "--target=i386-pc", "--recheck", disk],
            check=True,
        )
        subprocess.run(
            ["arch-chroot", str(target), "grub-mkconfig", "-o", "/boot/grub/grub.cfg"],
            check=True,
        )

        grub_cfg = target / "boot/grub/grub.cfg"
        generated = grub_cfg.read_text()
        if "menuentry 'Omarchy 4.6.0'" not in generated or f"cryptdevice=UUID={luks_uuid}:omarchy_root" not in generated:
            raise RuntimeError("Generated GRUB configuration does not contain the encrypted Omarchy boot entry")
        print("GRUB BIOS installation and encrypted Omarchy menu entry verified.")
    except Exception:
        # The official Limine BIOS installation remains the recovery path if GRUB fails.
        try:
            subprocess.run(
                ["arch-chroot", str(target), "limine", "bios-install", disk],
                check=True,
            )
            print("GRUB setup failed; restored Omarchy's Limine BIOS boot code as a fallback.")
        except Exception as fallback_error:
            print(f"WARNING: Limine fallback also failed: {fallback_error}", file=sys.stderr)
        raise

sys.exit(0)
PY
  chmod 700 "$INSTALL_RUNNER"
}

run_official_install() {
  export OMARCHY_INSTALL_CONFIG="$INSTALL_CONFIG"
  export OMARCHY_INSTALL_CREDS="$INSTALL_CREDS"
  export OMARCHY_INSTALL_LOG_FILE="$INSTALL_LOG"
  export OMARCHY_ISO_LANGUAGE="en"
  export OMARCHY_DASHBOARD_TTY="$(tty)"
  export OMARCHY_CUSTOM_BOOTLOADER="$BOOTLOADER"
  export OMARCHY_TARGET_DISK="$TARGET_DISK"
  export OMARCHY_BOOT_PARTITION="$BOOT_PARTITION"
  export OMARCHY_LUKS_UUID="$LUKS_UUID"

  write_official_runner
  touch "$INSTALL_LOG"
  mkdir -p /run/omarchy-install
  /usr/local/bin/omarchy-install-dashboard \
    "$INSTALL_LOG" "$INSTALL_STATE" -- /usr/bin/python3 "$INSTALL_RUNNER"
}

perform_installation() {
  check_official_runtime
  prepare_partition_plan
  PASSWORD_HASH=$(printf '%s' "$PASSWORD" | openssl passwd -6 -stdin)
  [[ -n $PASSWORD_HASH ]] || die "Could not create the SHA-512 password hash."

  verify_install_media
  create_partition_layout
  format_and_mount_target
  write_official_install_config
  unset PASSWORD PASSWORD_CONFIRM PASSWORD_HASH

  STATUS_MESSAGE="Handing the prepared target to Omarchy 4.6.0..."
  PAGE=progress
  render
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
    frame_line "$RED" "Selected partition will be split into /boot and encrypted root, then erased."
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
    frame_line "$WHITE" "[1] Limine — FAT32 /boot (Omarchy 4.6.0 layout)"
    frame_line "$WHITE" "[2] GRUB — ext4 /boot (custom BIOS layout)"
    frame_rule
    frame_line "$WHITE" "Target: ${TARGET_PARTITION:-unset} | Parent drive: ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Choose a bootloader.}"
  elif [[ ${PAGE:-welcome} == username ]]; then
    frame_line "$GREEN" "CREATE USER"
    frame_line "$WHITE" "Choose the username for your Omarchy account."
    frame_line "$WHITE" "Allowed: lowercase letters, numbers, _ and -."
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
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Language  : English (en_US.UTF-8)"
    frame_line "$WHITE" "Keyboard  : ${KEYBOARD_LABEL:-unset}"
    frame_line "$WHITE" "Timezone  : ${TIMEZONE:-unset}"
    frame_line "$WHITE" "Hostname  : ${HOSTNAME:-omarchy}"
    frame_rule
    frame_line "$RED" "WARNING: selected partition WILL BE REPARTITIONED and erased."
    frame_line "$WHITE" "Its final 2 GiB become /boot; the remainder becomes LUKS2 containing Btrfs."
    frame_line "$WHITE" "Other partitions are not formatted or moved; target disk MBR boot code is replaced."
    frame_line "$WHITE" "${STATUS_MESSAGE:-Review all details carefully.}"
    frame_line "$GREEN" "[Y] CONFIRM     [N] CANCEL"
  elif [[ ${PAGE:-welcome} == progress ]]; then
    frame_line "$GREEN" "INSTALLING OMARCHY 4.6.0"
    frame_line "$WHITE" "${STATUS_MESSAGE:-Preparing installation...}"
    frame_rule
    frame_line "$GREEN" "[                              ] 0%"
    frame_line "$WHITE" "Progress will be tied to completed installation stages."
  elif [[ ${PAGE:-welcome} == reboot ]]; then
    frame_line "$GREEN" "INSTALLATION COMPLETE"
    frame_line "$WHITE" "Omarchy 4.6.0 installation has finished."
    frame_rule
    frame_line "$GREEN" "Remove the installer USB and reboot the computer."
    frame_line "$WHITE" "Press Enter when you are ready to reboot."
  elif [[ ${PAGE:-welcome} == error ]]; then
    frame_line "$RED" "INSTALLATION FAILED"
    frame_line "$WHITE" "${STATUS_MESSAGE:-The installation did not complete.}"
    frame_rule
    frame_line "$WHITE" "Log: /var/log/omarchy-install.log"
    frame_line "$WHITE" "Do not assume the target is bootable."
    frame_line "$WHITE" "A Limine fallback may have been restored after a GRUB failure."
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
set_stage 3 " OK " "Block devices listed. No disk has been modified."
set_stage 4 "WAIT" "Protected MBR installation engine is not yet connected."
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
            [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] && break
            STATUS_MESSAGE="Invalid username. Use lowercase letters, numbers, _ or -."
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
            if perform_installation; then
              PAGE=reboot
              STATUS_MESSAGE="Installation complete. The target is ready to boot."
              render
              printf '\n\033[?25h'
              read -r -p "Press Enter to return to the shell... " _ </dev/tty
              exit 0
            else
              PAGE=error
              STATUS_MESSAGE="Installation failed. Review /var/log/omarchy-install.log before rebooting."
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

