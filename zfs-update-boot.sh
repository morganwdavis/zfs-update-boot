#!/bin/sh
#
# zfs-update-boot.sh - Inspect and safely update GPT boot code on FreeBSD.
# For FreeBSD 14+, amd64 and arm64 GPT systems.
#
# Never formats a partition unless --init-esp is given AND fstyp(8) finds no
# filesystem on it (a blank ESP, e.g. after copying a partition table to a
# replacement disk). Default actions only copy two loader files onto an
# existing FAT ESP (backed up to /var/backups first) and write
# freebsd-boot/pmbr bootcode via gpart(8). Pool/data partitions untouched.
#
# EFI updates go in place (writes through /boot/efi if already mounted, else
# self-mounts) and are byte-verified after writing. arm64 is EFI-only;
# --init-esp is amd64-only since arm64 ESPs may also hold board firmware/DTBs.
#
# Run as root. --dry-run previews everything and writes nothing. Color is
# used on a real terminal only (set NO_COLOR=1 to disable). Exit 1 if a
# write/verify failed or an ESP needs manual attention.

VERSION="2.1.0"
PROG=${0##*/}

LOADER_EFI="/boot/loader.efi"
PMBR="/boot/pmbr"
BOOTCODE=""                         # gptzfsboot or gptboot; set after uname/rootfs

MNT=""                              # private scratch mountpoint, never /mnt
BACKUP=""                           # private backup dir, created on first backup
EFI_STARTUP="startup.nsh"
EFI_LOADERPATH="efi/freebsd/loader.efi"
EFI_BOOTFILE=""                     # BOOTx64.efi (amd64) or bootaa64.efi (arm64)
EFI_BOOTPATH=""

DRYRUN=0
ASSUME_YES=0
INIT_ESP=0                          # 1 only with --init-esp: allow formatting a blank ESP
MOUNTED=0                           # 1 while WE hold a mount on $MNT
work=""
FAILURES=0                          # writes or verifies that failed
ATTENTION=0                         # ESPs left alone that need a human

EFI_MP=""; EFI_SELF_MOUNTED=0; EFI_REMOUNTED_RO=0   # per-disk EFI mount state
EFI_REASON=""                                       # set by efi_check_dir() on mismatch

C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""

usage() {
	cat <<EOF
$PROG v$VERSION - inspect and safely update GPT boot code on FreeBSD.

Usage: $PROG [-n] [-y] [--init-esp] [-h]

Options:
  -n, --dry-run    Show what would be done; write nothing.
  -y, --yes        Do not prompt; apply the proposed plan (still non-
                   destructive unless --init-esp is also given).
      --init-esp   Allow formatting an ESP that holds no filesystem at all
                   (amd64 only). DESTRUCTIVE. Off by default.
  -h, --help, -?   This help.
  -V, --version    Print version and exit.

Run as root. Disks already up-to-date are skipped automatically. EFI loaders
are updated in place with a backup (/var/backups) and post-write verify; a
partition is never formatted unless you pass --init-esp and it is blank.
Output is colored on a real terminal; set NO_COLOR=1 to disable.
EOF
}

die() {
	printf '%s: %s\n' "$PROG" "$1" >&2
	exit "${2:-1}"
}

# Restores mount state and removes the scratch dir/work file. Runs once on
# any exit, including via the signal handlers below. Backups are kept.
# shellcheck disable=SC2329  # invoked via trap
cleanup() {
	if [ "$EFI_REMOUNTED_RO" -eq 1 ] && [ -n "$EFI_MP" ]; then
		mount -u -o ro "$EFI_MP" 2>/dev/null
	fi
	[ "$MOUNTED" -eq 1 ] && umount "$MNT" 2>/dev/null
	[ -n "$MNT" ] && [ -d "$MNT" ] && rmdir "$MNT" 2>/dev/null
	[ -n "$work" ] && rm -f "$work"
}

# Prompt gate. Auto-approves under --dry-run or --yes.
confirm() {
	{ [ "$DRYRUN" -eq 1 ] || [ "$ASSUME_YES" -eq 1 ]; } && return 0
	printf '\n%sType '\''YES'\'' to proceed, anything else to skip: %s' "$C_BOLD" "$C_RESET"
	read -r _ans
	[ "$_ans" = "YES" ] && return 0
	warn "Skipped."
	return 1
}

ok()   { printf '%s%s%s\n' "$C_GREEN" "$1" "$C_RESET"; }
warn() { printf '%s%s%s\n' "$C_YELLOW" "$1" "$C_RESET"; }
dry()  { printf '  %s[dry-run] %s; nothing written.%s\n' "$C_YELLOW" "$1" "$C_RESET"; }

fail() {  # $1 = message; counts toward the exit status
	printf '%s%s%s\n' "$C_RED$C_BOLD" "$1" "$C_RESET" >&2
	FAILURES=$((FAILURES + 1))
}

hr() {
	printf '%s%s%s\n' "$C_DIM" '--------------------------------------------------------------------' "$C_RESET"
}

section() {  # $1 = title
	printf '\n%s%s%s%s\n' "$C_BOLD" "$C_CYAN" "$1" "$C_RESET"
	hr
}

step() {  # $1 = dev, $2 = what, $3 = part index
	printf '\n%s== %s: %s (partition %s) ==%s\n' "$C_BOLD$C_CYAN" "$1" "$2" "$3" "$C_RESET"
}

# Aligned label/value row, label column fixed-width so values line up.
info_line() {  # $1 = label, $2 = value
	printf '  %s%-18s%s%s\n' "$C_DIM" "$1:" "$C_RESET" "$2"
}

# Scan result row. Padding applies to the status text only, so columns align
# with or without color.
scan_line() {  # $1 = kind, $2 = part, $3 = status, $4 = color, $5 = detail
	printf '    %-12s (partition %s): %s%-9s%s- %s\n' "$1" "$2" "$4" "$3" "$C_RESET" "$5"
}

# Final summary + exit status, shared by the nothing-to-do and applied paths.
finish() {  # $1 = success message
	if [ "$FAILURES" -gt 0 ]; then
		printf '%sDone, with %d failure(s): see the red lines above.%s\n' "$C_BOLD$C_RED" "$FAILURES" "$C_RESET"
		exit 1
	fi
	if [ "$ATTENTION" -gt 0 ]; then
		printf '%s%s; %d EFI partition(s) need manual attention (see above).%s\n' \
			"$C_BOLD$C_YELLOW" "$1" "$ATTENTION" "$C_RESET"
		exit 1
	fi
	printf '%s%s%s\n' "$C_BOLD$C_GREEN" "$1" "$C_RESET"
	exit 0
}

do_mount() {  # $1 = device path, $2 = mount option string
	mount -t msdosfs -o "$2" "$1" "$MNT" 2>/dev/null || return 1
	MOUNTED=1
}

# Clears MOUNTED only on success, so a failed (busy) umount isn't silently
# forgotten; the exit trap will retry it.
do_umount() {
	if umount "$MNT" 2>/dev/null; then
		MOUNTED=0
		return 0
	fi
	return 1
}

# Mountpoint of an already-mounted ESP (checks both the raw provider and its
# gpt label), or nothing if it isn't mounted.
esp_mountpoint() {  # $1 = dev, $2 = part index
	_lbl=$(gpart show -l "$1" 2>/dev/null | awk -v p="$2" '$3==p{print $4; exit}')
	_ld=""
	[ -n "$_lbl" ] && [ -e "/dev/gpt/$_lbl" ] && _ld="/dev/gpt/$_lbl"
	mount | awk -v a="/dev/${1}p${2}" -v b="$_ld" '$1==a || (b!="" && $1==b){print $3; exit}'
}

mount_is_ro() {  # $1 = mountpoint
	mount | awk -v mp="$1" '$3==mp{print; exit}' | grep -q 'read-only'
}

# Any filesystem/metadata fstyp(8) recognizes, empty if none. -u adds ZFS,
# GELI etc., so a partition holding anything identifiable is never formatted.
fs_type() {  # $1 = device path
	fstyp -u "$1" 2>/dev/null
}

# 0 if the legacy bootcode matches $BOOTCODE, 1 if stale, 2 if undetermined.
# cmp -n reads via stdio in sector-aligned buffers; dd bs=<non-sector-size>
# on a raw GEOM provider can reject or short-read.
legacy_current() {  # $1 = dev, $2 = part index
	_size=$(stat -f %z "$BOOTCODE" 2>/dev/null) || return 2
	[ "$_size" -gt 0 ] 2>/dev/null || return 2
	cmp -s -n "$_size" "$BOOTCODE" "/dev/${1}p${2}" 2>/dev/null
	_rc=$?
	[ "$_rc" -gt 1 ] && return 2
	return "$_rc"
}

# 0 if both loaders under a base dir match $LOADER_EFI; else 1 with
# EFI_REASON naming each stale/missing file (a boolean alone would mislead
# the scan/verify text about which loader is the problem).
efi_check_dir() {  # $1 = base dir
	EFI_REASON=""
	for _rel in "$EFI_BOOTPATH" "$EFI_LOADERPATH"; do
		if [ ! -f "$1/$_rel" ]; then
			EFI_REASON="${EFI_REASON:+$EFI_REASON; }${_rel##*/} is missing"
		elif ! cmp -s "$LOADER_EFI" "$1/$_rel" 2>/dev/null; then
			EFI_REASON="${EFI_REASON:+$EFI_REASON; }${_rel##*/} differs from $LOADER_EFI"
		fi
	done
	[ -z "$EFI_REASON" ]
}

# 0 if the ESP loaders match, 1 if any differ/missing, 2 if unmountable.
efi_current() {  # $1 = dev, $2 = part index
	_mp=$(esp_mountpoint "$1" "$2")
	if [ -n "$_mp" ]; then
		efi_check_dir "$_mp"
		return
	fi
	do_mount "/dev/${1}p${2}" "ro,longnames" || return 2
	efi_check_dir "$MNT"
	_rc=$?
	do_umount
	return "$_rc"
}

# Obtains a writable ESP mount, reusing an existing mount when present.
# Sets EFI_MP/EFI_SELF_MOUNTED/EFI_REMOUNTED_RO; returns 1 if none available.
efi_writable_mount() {  # $1 = dev, $2 = part index
	EFI_MP=""; EFI_SELF_MOUNTED=0; EFI_REMOUNTED_RO=0
	_mp=$(esp_mountpoint "$1" "$2")
	if [ -n "$_mp" ]; then
		EFI_MP="$_mp"
		if mount_is_ro "$_mp"; then
			# Set the restore flag before remounting, so an interrupt
			# mid-remount still gets flipped back to ro by cleanup().
			EFI_REMOUNTED_RO=1
			if [ "$DRYRUN" -eq 0 ]; then
				mount -u -o rw "$_mp" 2>/dev/null || return 1
			fi
		fi
		return 0
	fi
	_mode="rw,longnames"
	[ "$DRYRUN" -eq 1 ] && _mode="ro,longnames"
	do_mount "/dev/${1}p${2}" "$_mode" || return 1
	EFI_MP="$MNT"
	EFI_SELF_MOUNTED=1
}

efi_release() {
	if [ "$EFI_SELF_MOUNTED" -eq 1 ]; then
		do_umount
	elif [ "$EFI_REMOUNTED_RO" -eq 1 ] && [ "$DRYRUN" -eq 0 ]; then
		mount -u -o ro "$EFI_MP" 2>/dev/null
	fi
	EFI_MP=""; EFI_SELF_MOUNTED=0; EFI_REMOUNTED_RO=0
}

# Backs up an ESP file into a private 0700 dir under /var/backups: survives
# the reboot where a bad loader would be noticed, and a fixed /tmp name would
# let a local user symlink-redirect root's cp.
backup_file() {  # $1 = file, $2 = backup name
	if [ -z "$BACKUP" ]; then
		BACKUP=$(mktemp -d "/var/backups/${PROG%.sh}.XXXXXX") \
			|| { fail "cannot create backup dir in /var/backups"; return 1; }
	fi
	cp -p "$1" "$BACKUP/$2" || { fail "backup of $1 failed"; return 1; }
	printf '  %sbacked up %s -> %s/%s%s\n' "$C_DIM" "$1" "$BACKUP" "$2" "$C_RESET"
}

# Installs the loaders + startup.nsh onto the ESP at $EFI_MP, backing up any
# existing file first. Copy-then-rename so an interrupted or ENOSPC copy
# leaves the old loader bootable. 1 (already counted) on any failure.
efi_apply() {  # $1 = dev, $2 = part index
	for _rel in "$EFI_BOOTPATH" "$EFI_LOADERPATH" "efi/boot/$EFI_STARTUP"; do
		_tgt="$EFI_MP/$_rel"
		mkdir -p "${_tgt%/*}" || { fail "mkdir ${_tgt%/*} failed"; return 1; }
		if [ -f "$_tgt" ]; then
			backup_file "$_tgt" "${1}p${2}-${_rel##*/}.old" || return 1
		fi
		if ! case ${_rel##*/} in
			"$EFI_STARTUP") printf '%s\n' "$EFI_BOOTFILE" > "$_tgt.new" ;;
			*) cp "$LOADER_EFI" "$_tgt.new" ;;
		esac || ! mv -f "$_tgt.new" "$_tgt"; then
			rm -f "$_tgt.new"
			fail "writing $_tgt failed; previous file left in place"
			return 1
		fi
		printf '  %swrote %s%s\n' "$C_DIM" "$_tgt" "$C_RESET"
	done
}

# newfs_msdos options for an ESP. Bare -F 32 auto-sizes clusters (16K at
# 260M) below FAT32's 65525-cluster minimum; bsdinstall's -c 1 fits. FAT16
# only when even 1-sector clusters fall short (<~33M 512n, <~258M 4Kn).
esp_newfs_opts() {  # $1 = device path
	# shellcheck disable=SC2046  # split diskinfo's sectorsize/sectors into $1 $2
	set -- $(diskinfo "$1" 2>/dev/null | awk '{print $2, $4}')
	[ -n "$2" ] || return 1
	# clusters ~= (sectors - 32 reserved) / (1 + 2 FATs * 4 B / sectorsize);
	# 66000 leaves margin over 65525 for the estimate's rounding.
	if [ $(( ($2 - 32) * $1 / ($1 + 8) )) -ge 66000 ]; then
		printf '%s\n' '-F 32 -c 1 -L EFISYS'
	else
		printf '%s\n' '-F 16 -L EFISYS'
	fi
}

# Destructive: formats a blank ESP and mounts it on $MNT as the EFI target.
# Re-checks fstyp: the disk may have changed since the scan and the prompt.
efi_format() {  # $1 = dev, $2 = part index
	_path="/dev/${1}p${2}"
	_fs=$(fs_type "$_path")
	[ -z "$_fs" ] || { fail "refusing to format $_path: it now holds $_fs"; return 1; }
	_opts=$(esp_newfs_opts "$_path") || { fail "cannot read size of $_path"; return 1; }
	# shellcheck disable=SC2086  # $_opts is several options
	newfs_msdos $_opts "$_path" || { fail "newfs_msdos $_path failed"; return 1; }
	do_mount "$_path" "rw,longnames" || { fail "mount $_path failed after newfs"; return 1; }
	EFI_MP="$MNT"; EFI_SELF_MOUNTED=1; EFI_REMOUNTED_RO=0
}

# Guidance for a blank ESP when formatting is not allowed this run.
efi_init_guidance() {  # $1 = dev, $2 = part index
	warn "EFI partition ${1}p${2} holds no filesystem."
	printf 'Skipping it (safe default: this script will not format a disk).\n'
	if [ "$arch" != "amd64" ]; then
		printf 'On %s the ESP may also hold board firmware or DTBs; automated\n' "$arch"
		printf 'formatting is disabled here. Initialize by hand only if you are sure:\n'
	else
		printf 'If you are certain this ESP is FreeBSD-only and should be\n'
		printf 'initialized, re-run with --init-esp, or do it by hand:\n'
	fi
	_opts=$(esp_newfs_opts "/dev/${1}p${2}") || _opts="-F 32 -c 1"
	printf '  newfs_msdos %s /dev/%sp%s\n' "$_opts" "$1" "$2"
	printf '  mount -t msdosfs /dev/%sp%s /mnt\n' "$1" "$2"
	printf '  mkdir -p /mnt/efi/boot /mnt/efi/freebsd\n'
	printf '  cp %s /mnt/%s\n' "$LOADER_EFI" "$EFI_BOOTPATH"
	printf '  cp %s /mnt/%s\n' "$LOADER_EFI" "$EFI_LOADERPATH"
	printf '  umount /mnt\n'
}

update_legacy() {  # $1 = dev, $2 = part index
	step "$1" "legacy boot code" "$2"
	if [ ! -r "$PMBR" ] || [ ! -r "$BOOTCODE" ]; then
		warn "Skipping: missing $PMBR or $BOOTCODE." >&2
		return 0
	fi
	printf 'Plan:\n  gpart bootcode -b %s -p %s -i %s %s\n' "$PMBR" "$BOOTCODE" "$2" "$1"
	confirm || return 0
	if [ "$DRYRUN" -eq 1 ]; then
		dry "command shown above"
		return 0
	fi
	if ! gpart bootcode -b "$PMBR" -p "$BOOTCODE" -i "$2" "$1"; then
		fail "FAILED to write legacy boot code on $1."
	elif legacy_current "$1" "$2"; then
		ok "Legacy boot code updated and verified on $1."
	else
		fail "WARNING: post-write verify FAILED on $1."
	fi
}

update_efi() {  # $1 = dev, $2 = part index, $3 = emode (inplace|init)
	step "$1" "EFI system partition" "$2"

	if [ "$3" = "init" ]; then
		if [ "$INIT_ESP" -eq 0 ] || [ "$arch" != "amd64" ]; then
			efi_init_guidance "$1" "$2"
			ATTENTION=$((ATTENTION + 1))
			return 0
		fi
		printf '%sDESTRUCTIVE: formatting /dev/%sp%s erases everything on it.%s\n' \
			"$C_RED$C_BOLD" "$1" "$2" "$C_RESET"
		printf 'fstyp found no filesystem on it; continue only if that is expected.\n'
		_opts=$(esp_newfs_opts "/dev/${1}p${2}") || _opts="(size unknown)"
		printf 'Plan:\n  newfs_msdos %s /dev/%sp%s\n  install loaders\n' "$_opts" "$1" "$2"
		confirm || return 0
		if [ "$DRYRUN" -eq 1 ]; then
			dry "would format and install"
			return 0
		fi
		efi_format "$1" "$2" || return 0
		_done="ESP initialized"
	else
		if ! efi_writable_mount "$1" "$2"; then
			fail "Could not get a writable ESP mount; skipping $1."
			return 0
		fi
		if [ "$EFI_SELF_MOUNTED" -eq 1 ]; then
			printf 'Target: %s  (/dev/%sp%s)  [mounted by script]\n' "$EFI_MP" "$1" "$2"
		else
			printf 'Target: %s  [already mounted (write-through)]\n' "$EFI_MP"
		fi
		printf 'Plan: back up and overwrite in place:\n'
		printf '  %s/%s\n' "$EFI_MP" "$EFI_BOOTPATH" "$EFI_MP" "$EFI_LOADERPATH"
		if ! confirm; then
			efi_release
			return 0
		fi
		if [ "$DRYRUN" -eq 1 ]; then
			dry "would back up and copy loaders"
			efi_release
			return 0
		fi
		_done="EFI loaders updated"
	fi

	if ! efi_apply "$1" "$2"; then
		efi_release
		return 0
	fi
	efi_check_dir "$EFI_MP"
	_ok=$?
	efi_release
	if [ "$_ok" -eq 0 ]; then
		ok "$_done and verified on $1."
	else
		fail "WARNING: post-write verify FAILED on $1 ($EFI_REASON)${BACKUP:+; backups in $BACKUP}."
	fi
}

# Root tool: fixed PATH. A VS Code terminal's PATH lists /compat/linux/* first,
# whose Linux uname/mount/stat/awk break every parse below.
PATH=/sbin:/bin:/usr/sbin:/usr/bin
export PATH
# Still not FreeBSD = started by a Linux-ABI shell, where the linuxulator maps
# /bin, /usr/bin to /compat/linux first. Re-exec under native /rescue/sh (no
# /compat/linux shadow); guard var stops a loop.
if [ "$(uname -s)" != "FreeBSD" ]; then
	if [ -z "${ZFS_UPDATE_BOOT_REEXEC:-}" ] && [ -x /rescue/sh ]; then
		ZFS_UPDATE_BOOT_REEXEC=1 exec /rescue/sh "$0" "$@"
	fi
	die "running under Linux emulation; run from a native FreeBSD shell" 1
fi

while [ $# -gt 0 ]; do
	case $1 in
		-n|--dry-run) DRYRUN=1 ;;
		-y|--yes) ASSUME_YES=1 ;;
		--init-esp) INIT_ESP=1 ;;
		-h|--help|-\?) usage; exit 0 ;;
		-V|--version) printf '%s %s\n' "$PROG" "$VERSION"; exit 0 ;;
		--) shift; break ;;
		-*) usage >&2; die "unknown option: $1" 2 ;;
		*) usage >&2; die "unexpected argument: $1" 2 ;;
	esac
	shift
done
[ $# -eq 0 ] || die "unexpected argument: $1" 2

[ "$(id -u)" -eq 0 ] || die "must be run as root" 1
command -v gpart >/dev/null 2>&1 || die "gpart not found" 1

# Color only on an interactive terminal with a capable TERM and no NO_COLOR.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ] \
	&& command -v tput >/dev/null 2>&1 \
	&& [ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]; then
	C_RESET=$(tput sgr0)
	C_BOLD=$(tput bold)
	C_DIM=$(tput dim 2>/dev/null || printf '')
	C_RED=$(tput setaf 1)
	C_GREEN=$(tput setaf 2)
	C_YELLOW=$(tput setaf 3)
	C_CYAN=$(tput setaf 6)
fi

# amd64: BOOTx64.efi, plus optional legacy pmbr/gptzfsboot|gptboot.
# arm64: EFI-only, boots bootaa64.efi, no legacy bootcode.
arch=$(uname -m)
case $arch in
	amd64) EFI_BOOTFILE="BOOTx64.efi" ;;
	arm64) EFI_BOOTFILE="bootaa64.efi" ;;
	*) die "unsupported architecture '$arch'; supports amd64 and arm64" 1 ;;
esac
EFI_BOOTPATH="efi/boot/${EFI_BOOTFILE}"

# Private scratch mountpoint, never /mnt, so a killed prior run can't block
# this one. Signal traps call exit explicitly so the EXIT trap fires exactly
# once and actually stops the script, rather than resuming after cleanup.
MNT=$(mktemp -d -t "${PROG%.sh}.mnt") || die "mktemp -d failed" 1
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

printf '%s%s v%s%s\n' "$C_BOLD" "$PROG" "$VERSION" "$C_RESET"
if [ "$INIT_ESP" -eq 1 ]; then
	printf '\n%s%s!! --init-esp is ACTIVE for this run !!%s\n' "$C_BOLD" "$C_RED" "$C_RESET"
	printf '%sAn EFI partition holding no filesystem at all will be FORMATTED\n' "$C_YELLOW"
	printf 'before the loaders are installed. Mountable ESPs are always updated\n'
	printf 'in place, and an ESP with a damaged filesystem is never formatted.%s\n' "$C_RESET"
else
	printf 'Safe by default: in-place loader updates with backups; no partition is\n'
	printf 'formatted unless you pass --init-esp.\n'
fi
[ "$DRYRUN" -eq 1 ] && printf '\n%s(dry-run: nothing will be written)%s\n' "$C_YELLOW" "$C_RESET"

# Legacy bootcode applies to amd64 only; picked from the root fs type.
rootfs=$(mount | awk '$3=="/"{print $4; exit}' | tr -d '()' | awk -F, '{print $1}')
if [ "$arch" = "amd64" ]; then
	case $rootfs in
		ufs) BOOTCODE="/boot/gptboot" ;;
		*) BOOTCODE="/boot/gptzfsboot" ;;
	esac
fi

bootmethod=$(sysctl -n machdep.bootmethod 2>/dev/null)
printf '\n'
info_line "Architecture" "$arch"
info_line "Boot method" "${bootmethod:-unknown}"
if [ -n "$BOOTCODE" ]; then
	info_line "Root fs" "${rootfs:-unknown}"
	info_line "Legacy bootcode" "$BOOTCODE"
	info_line "EFI loader" "$EFI_BOOTFILE (if present)"
else
	info_line "Legacy boot" "not applicable (EFI-only)"
	info_line "EFI loader" "$EFI_BOOTFILE"
fi

gpt_devices=$(gpart show 2>/dev/null | awk '/=>/ && /GPT/ {print $4}')
[ -n "$gpt_devices" ] || die "no GPT devices found" 1

# Record format (pipe-delimited so empty fields, e.g. no freebsd-boot, survive
# read-back): dev|bpart|epart|nboot|emode
#   nboot: 0|1 (legacy needs update)   emode: none|inplace|init (EFI action)

work=$(mktemp -t "${PROG%.sh}") || die "mktemp failed" 1
needing=0

section "Scanning GPT boot status (read-only)"
for dev in $gpt_devices; do
	show=$(gpart show "$dev")
	# A disk holding a FreeBSD root: ZFS (gptzfsboot) or UFS (gptboot)
	printf '%s\n' "$show" | grep -qE ' freebsd-(zfs|ufs) ' || continue

	bpart=$(printf '%s\n' "$show" | awk '/ freebsd-boot /{print $3; exit}')
	epart=$(printf '%s\n' "$show" | awk '/ efi /{print $3; exit}')

	nboot=0
	emode="none"

	printf '\n  %s%s%s\n' "$C_BOLD" "$dev" "$C_RESET"

	if [ -n "$bpart" ] && [ -n "$BOOTCODE" ]; then
		if [ ! -r "$BOOTCODE" ]; then
			scan_line freebsd-boot "$bpart" unknown "$C_YELLOW" "$BOOTCODE not found on this system"
		else
			legacy_current "$dev" "$bpart"
			case $? in
				0) scan_line freebsd-boot "$bpart" current "$C_GREEN" "matches $BOOTCODE" ;;
				1) scan_line freebsd-boot "$bpart" STALE "$C_RED" "on-disk code differs from $BOOTCODE"
					nboot=1 ;;
				*) scan_line freebsd-boot "$bpart" unknown "$C_YELLOW" "could not read the partition to compare" ;;
			esac
		fi
	elif [ -n "$bpart" ]; then
		scan_line freebsd-boot "$bpart" n/a "$C_DIM" "$arch is EFI-only, legacy bootcode is not used"
	fi

	if [ -n "$epart" ]; then
		if [ ! -r "$LOADER_EFI" ]; then
			scan_line efi "$epart" unknown "$C_YELLOW" "$LOADER_EFI not found on this system"
		else
			efi_current "$dev" "$epart"
			case $? in
				0) scan_line efi "$epart" current "$C_GREEN" "matches $LOADER_EFI" ;;
				1) scan_line efi "$epart" STALE "$C_RED" "$EFI_REASON"
					emode="inplace" ;;
				*)
					# Unmountable: only a blank partition may be offered
					# for init; a damaged FAT or foreign data is left alone.
					_fs=$(fs_type "/dev/${dev}p${epart}")
					if [ -z "$_fs" ]; then
						scan_line efi "$epart" BLANK "$C_YELLOW" "no filesystem; needs initializing"
						emode="init"
					else
						_hint="wipe it by hand if it is leftover data"
						[ "$_fs" = "msdosfs" ] && _hint="check it with fsck_msdosfs"
						scan_line efi "$epart" unknown "$C_YELLOW" \
							"holds $_fs but will not mount; not touching it ($_hint)"
						ATTENTION=$((ATTENTION + 1))
					fi
					;;
			esac
		fi
	fi

	if [ -z "$bpart" ] && [ -z "$epart" ]; then
		printf '    %s(no freebsd-boot or efi partition found on this disk)%s\n' "$C_DIM" "$C_RESET"
	fi

	if [ "$nboot" -eq 1 ] || [ "$emode" != "none" ]; then
		needing=$((needing + 1))
		printf '%s|%s|%s|%s|%s\n' "$dev" "$bpart" "$epart" "$nboot" "$emode" >> "$work"
	fi
done

if [ "$needing" -eq 0 ]; then
	printf '\n'
	finish "All updatable boot code is current. Nothing to do."
fi

section "Proposed changes ($needing disk(s) need updates)"
while IFS='|' read -r dev bpart epart nboot emode <&3; do
	printf '\n  %s%s%s\n' "$C_BOLD" "$dev" "$C_RESET"
	[ "$nboot" = "1" ] && printf '    - update legacy bootcode (gpart bootcode -i %s)\n' "$bpart"
	case $emode in
		inplace) printf '    - update EFI loaders in place (backup + verify)\n' ;;
		init)
			if [ "$arch" != "amd64" ]; then
				printf '    %s- skip blank EFI partition (initialize by hand on %s)%s\n' \
					"$C_YELLOW" "$arch" "$C_RESET"
			elif [ "$INIT_ESP" -eq 1 ]; then
				printf '    %s- FORMAT the blank EFI partition and install loaders (--init-esp)%s\n' \
					"$C_RED$C_BOLD" "$C_RESET"
			else
				printf '    %s- skip blank EFI partition (re-run with --init-esp to format it)%s\n' \
					"$C_YELLOW" "$C_RESET"
			fi
			;;
	esac
done 3< "$work"
printf '\n  %sPool and data partitions are not touched.%s\n' "$C_DIM" "$C_RESET"

# fd 3, not stdin: update_legacy/update_efi call confirm(), which reads 'YES'
# from the terminal on fd 0. Reading the work file on fd 0 here instead would
# let those nested reads steal lines from it, resolving every prompt to an
# empty answer the instant the file ran out.
section "Applying updates"
while IFS='|' read -r dev bpart epart nboot emode <&3; do
	[ "$nboot" = "1" ] && update_legacy "$dev" "$bpart"
	[ "$emode" != "none" ] && update_efi "$dev" "$epart" "$emode"
done 3< "$work"

printf '\n'
hr
finish "Done."
