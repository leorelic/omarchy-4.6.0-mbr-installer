#!/usr/bin/env bash
#
# Omarchy 4.6.0 — Legacy BIOS/MBR partition installer
#
# This script is intentionally non-destructive until the target layout has
# been selected and confirmed. It never repartitions a disk, formats a
# partition, mounts USB 2, or installs a bootloader on its own.
#
# The Omarchy 4.6.0 ISO's protected/free-space configurator is UEFI-only.
# Its BIOS Limine path exists in the full-disk flow. A proper MBR
# partition-target flow therefore requires a matching BIOS branch in the
# ISO's pre-mounted orchestrator; merely changing the configurator's UEFI
# check would incorrectly route into the EFI installer.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ISO="$SCRIPT_DIR/omarchy-4.6.0-x86.iso"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '\n==> %s\n' "$*"; }

[[ $EUID -eq 0 ]] || die "Run from the Arch ISO as root."
[[ -f "$ISO" ]] || die "ISO not found beside installer.sh: $ISO"
command -v lsblk >/dev/null || die "lsblk is required."
command -v findmnt >/dev/null || die "findmnt is required."
command -v sfdisk >/dev/null || die "sfdisk is required."
command -v blkid >/dev/null || die "blkid is required."

printf '%s\n' "Omarchy 4.6.0 — MBR partition installer"
printf '%s\n' "ISO: $ISO"
printf '%s\n' "Boot mode: $([[ -d /sys/firmware/efi ]] && echo UEFI || echo Legacy BIOS)"
printf '\n'
lsblk -e7 -o NAME,PATH,SIZE,TYPE,FSTYPE,PARTTYPE,PARTLABEL,MOUNTPOINTS
printf '\n'

if [[ -d /sys/firmware/efi ]]; then
  die "This workflow is specifically for Legacy BIOS. Reboot the live USB in Legacy/CSM mode."
fi

info "Checking ISO integrity metadata"
if command -v sha256sum >/dev/null; then
  sha256sum "$ISO"
fi

cat <<'NOTICE'

Important:
The official Omarchy 4.6.0 BIOS Limine installer installs Limine to the
parent disk, but its protected partition-target installation path is
UEFI-only. The MBR partition-target path has not yet been implemented in
this script. It is unsafe to call the stock full-disk installer here:
that path can erase the selected disk and Windows partitions.

No disk has been modified. No partitions have been mounted or formatted.
NOTICE

exit 2
