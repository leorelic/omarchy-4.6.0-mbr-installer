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
for cmd in lsblk findmnt sfdisk blkid; do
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
  if $ALT_SCREEN; then
    printf '\033[0m\033[?25h\033[?1049l'
  fi
}
trap cleanup EXIT INT TERM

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
    frame_line "$WHITE" "No partition will be formatted or modified here."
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
    frame_line "$WHITE" "[1] Limine — included in the Omarchy ISO"
    frame_line "$WHITE" "[2] GRUB — available in Arch Live"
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
    frame_line "$WHITE" "Password input is hidden."
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Enter a strong password.}"
  elif [[ ${PAGE:-welcome} == locale ]]; then
    frame_line "$GREEN" "SELECT LOCALE"
    frame_line "$WHITE" "Example: en_US.UTF-8 (default)"
    frame_rule
    frame_line "$WHITE" "${STATUS_MESSAGE:-Enter the system locale.}"
  elif [[ ${PAGE:-welcome} == summary ]]; then
    frame_line "$GREEN" "REVIEW INSTALLATION"
    frame_line "$WHITE" "Partition : ${TARGET_PARTITION:-unset} (${TARGET_SIZE:-?}, ${TARGET_FS:-unknown})"
    frame_line "$WHITE" "Drive     : ${TARGET_DISK:-unknown}"
    frame_line "$WHITE" "Bootloader: ${BOOTLOADER:-unset}"
    frame_line "$WHITE" "Username  : ${USERNAME:-unset}"
    frame_line "$WHITE" "Password  : Set (hidden; shared for user/root/LUKS)"
    frame_line "$WHITE" "Locale    : ${LOCALE:-unset}"
    frame_rule
    frame_line "$RED" "No disks have been changed."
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
          case "$selection" in 1) BOOTLOADER="Limine";; 2) BOOTLOADER="GRUB";; *) STATUS_MESSAGE="Invalid bootloader choice."; render; read -r -p "Press Enter to exit..." _ </dev/tty; exit 2;; esac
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
            IFS= read -r -s PASSWORD </dev/tty
            printf '\nConfirm password: '
            IFS= read -r -s PASSWORD_CONFIRM </dev/tty
            printf '\n'
            [[ -n $PASSWORD && $PASSWORD == "$PASSWORD_CONFIRM" ]] && break
            unset PASSWORD PASSWORD_CONFIRM
            STATUS_MESSAGE="Passwords empty or did not match. Try again."
            render
          done
          unset PASSWORD_CONFIRM
          PAGE=locale
          LOCALE="en_US.UTF-8"
          STATUS_MESSAGE="Press Enter for en_US.UTF-8 or enter another locale."
          render
          printf '\nLocale [en_US.UTF-8]: '
          IFS= read -r locale_input </dev/tty
          [[ -n $locale_input ]] && LOCALE=$locale_input
          [[ $LOCALE =~ ^[A-Za-z0-9_@.-]+$ ]] || { STATUS_MESSAGE="Invalid locale."; render; read -r -p "Press Enter to exit..." _ </dev/tty; exit 2; }
          PAGE=summary
          STATUS_MESSAGE="Confirm only if all details are correct."
          render
          printf '\nConfirm installation? [y/N]: '
          IFS= read -r confirm </dev/tty
          unset PASSWORD
          if [[ ${confirm,,} == y || ${confirm,,} == yes ]]; then
            STATUS_MESSAGE="Confirmed, but the installation engine is not connected yet. No disks were changed."
            render
            printf '\n\033[?25h'
            read -r -p "Press Enter to exit safely... " _ </dev/tty
            exit 2
          fi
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

