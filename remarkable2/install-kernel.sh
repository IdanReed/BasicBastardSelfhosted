#!/usr/bin/env bash
# Boot the bundle's kernel on the tablet: a trial first, persisted only after.
#
#   remarkable2/install-kernel.sh [--bundle FILE]            trial (default)
#   remarkable2/install-kernel.sh [--bundle FILE] --persist
#   remarkable2/install-kernel.sh --restore-stock
#
# trial: stages the kernel under /opt/rm-lockdown/kernel and its modules under
#   /lib/modules/<bundle release> (a directory stock never uses), then kexecs
#   into it with the running command line. Nothing the bootloader reads is
#   touched: a hard power-hold reboot comes back on the stock kernel — where
#   the firewall cannot load, so Wi-Fi stays off until the next trial. Then it
#   waits for SSH over USB and checks the booted kernel against
#   kernel-required.txt and the firewall.
# --persist: from a trial-booted kernel only, and only with RECOVERY_REHEARSED=yes
#   in the pin. Copies zImage and the device tree into /boot, keeping the stock
#   files as *.stock.
# --restore-stock: puts the *.stock files back.
#
# Phase 0 facts this depends on (probe.sh): the stock kernel has kexec
# (zero-sugar_defconfig: CONFIG_KEXEC=y); the bootloader loads /boot/zImage and
# /boot/$DTB_NAME from the active root partition; /boot is a directory on that
# partition, not its own mount; every loaded stock module exists in the
# bundle's module tree (checked here before the trial).
set -euo pipefail
. "$(dirname "$0")/lib-desktop.sh"

bundle=$(default_bundle)
mode=trial
while (($#)); do
	case $1 in
	--bundle) bundle=$2 && shift ;;
	--persist) mode=persist ;;
	--restore-stock) mode=restore ;;
	--tablet) TABLET=$2 && shift ;;
	*) die "unknown argument: $1 (see the header of $0)" ;;
	esac
	shift
done

tablet_reachable
load_pin

boot_is_rootfs() {
	tablet 'b=$(stat -c %d /boot); r=$(stat -c %d /); [ "$b" = "$r" ]' ||
		die "/boot is its own filesystem on this tablet: the layout is not the one this script was written for (Phase 0)"
}

if [[ $mode == restore ]]; then
	boot_is_rootfs
	tablet "set -e; [ -e /boot/zImage.stock ] || { echo 'no /boot/zImage.stock: the stock kernel is already in place' >&2; exit 1; }
		grep -q ' / [^ ]* ro[, ]' /proc/mounts && mount -o remount,rw / || true
		cp /boot/zImage.stock /boot/zImage && rm /boot/zImage.stock
		[ ! -e '/boot/$DTB_NAME.stock' ] || { cp '/boot/$DTB_NAME.stock' '/boot/$DTB_NAME' && rm '/boot/$DTB_NAME.stock'; }
		sync"
	log "stock kernel restored; it takes effect on the next reboot (Wi-Fi then stays off: the firewall cannot load on stock)"
	exit 0
fi

open_bundle "$bundle"
check_pin
[[ $BUNDLE_KERNEL_SOURCE_REV == "$KERNEL_SOURCE_REV" ]] ||
	die "the bundle's kernel is built from $BUNDLE_KERNEL_SOURCE_REV, the pin expects $KERNEL_SOURCE_REV"
kdir=$BUNDLE_DIR/kernel
dtb=$kdir/dtbs/$DTB_NAME
[[ -r $dtb ]] || die "the bundle has no device tree named $DTB_NAME (has: $(ls "$kdir/dtbs" 2>/dev/null | tr '\n' ' '))"

required=$(grep -Ev '^\s*(#|$)' "$kdir/required-options" | tr '\n' ' ')
verify_booted() {
	local rel missing
	rel=$(tablet uname -r)
	[[ $rel == "$BUNDLE_KERNEL_RELEASE" ]] || die "tablet runs '$rel', not the bundle's kernel"
	missing=$(tablet "cfg=\$(/opt/rm-lockdown/bin/gzip -cd /proc/config.gz); for o in $required; do printf '%s\n' \"\$cfg\" | grep -qx \"CONFIG_\$o=y\" || printf ' %s' \$o; done")
	[[ -z $missing ]] || die "booted kernel lacks:$missing"
	tablet /opt/rm-lockdown/bin/firewall.sh check || die "booted, but the firewall is not loaded (journalctl -u rm-lockdown-firewall)"
	log "booted kernel $rel: all $(wc -w <<<"$required") required options built in, firewall loaded"
	tablet 'systemctl is-active rm-lockdown-tailscaled.service rm-lockdown-verify.timer || true' >&2
}

if [[ $mode == persist ]]; then
	[[ $RECOVERY_REHEARSED == yes ]] || die "pin: RECOVERY_REHEARSED is not yes. Rehearse recovery (Phase 0) before the bootloader ever loads this kernel"
	verify_booted
	boot_is_rootfs
	tablet "[ -e /boot/zImage ] && [ -e '/boot/$DTB_NAME' ]" || die "/boot/zImage or /boot/$DTB_NAME missing: not the layout probe.sh recorded"
	tablet "grep -q ' / [^ ]* ro[, ]' /proc/mounts && mount -o remount,rw / || true
		[ -e /boot/zImage.stock ] || cp /boot/zImage /boot/zImage.stock
		[ -e '/boot/$DTB_NAME.stock' ] || cp '/boot/$DTB_NAME' '/boot/$DTB_NAME.stock'"
	tablet "cat > /boot/zImage.new" <"$kdir/zImage"
	tablet "cat > '/boot/$DTB_NAME.new'" <"$dtb"
	[[ $(tablet "sha256sum /boot/zImage.new" | cut -d' ' -f1) == $(sha256sum "$kdir/zImage" | cut -d' ' -f1) ]] || die "zImage copy corrupt"
	tablet "mv /boot/zImage.new /boot/zImage && mv '/boot/$DTB_NAME.new' '/boot/$DTB_NAME' && sync"
	log "persisted. Reboot and check: uname -r should be $BUNDLE_KERNEL_RELEASE. Undo: install-kernel.sh --restore-stock"
	exit 0
fi

# trial
tablet '[ -x /opt/rm-lockdown/bin/firewall.sh ]' || die "install the userland first (install.sh --allow-radio-off): a trial boot without it would bring Wi-Fi up unfiltered"
rel=$(tablet uname -r)
[[ $rel != "$BUNDLE_KERNEL_RELEASE" ]] || die "already running the bundle's kernel; use --persist"

log "checking every loaded stock module exists in the bundle"
missing=()
for m in $(tablet "cut -d' ' -f1 /proc/modules"); do
	find "$kdir/lib/modules/$BUNDLE_KERNEL_RELEASE" -name "$m.ko*" -o -name "${m//_/-}.ko*" | grep -q . || missing+=("$m")
done
((${#missing[@]} == 0)) || die "stock loads modules the bundle does not build: ${missing[*]}"

need=$(du -sk "$kdir" | cut -f1)
free=$(tablet "df -k / | awk 'NR==2 {print \$4}'")
((free > need + 4096)) || die "rootfs has ${free}k free, the kernel and modules need ${need}k"

log "staging kernel and modules"
tablet "grep -q ' / [^ ]* ro[, ]' /proc/mounts && mount -o remount,rw / || true; rm -rf /opt/rm-lockdown/kernel '/lib/modules/$BUNDLE_KERNEL_RELEASE'; mkdir -p /opt/rm-lockdown/kernel"
tar -C "$kdir" -cf - zImage "dtbs/$DTB_NAME" | tablet "tar -C /opt/rm-lockdown/kernel -xf -"
tar -C "$kdir/lib/modules" -cf - "$BUNDLE_KERNEL_RELEASE" | tablet "tar -C /lib/modules -xf -"

log "kexec into $BUNDLE_KERNEL_RELEASE (hold power to return to stock if it never comes back)"
tablet "/opt/rm-lockdown/bin/kexec -l /opt/rm-lockdown/kernel/zImage --dtb='/opt/rm-lockdown/kernel/dtbs/$DTB_NAME' --command-line=\"\$(cat /proc/cmdline)\"" ||
	die "kexec -l failed; nothing changed"
ssh "${SSH_OPTS[@]}" -O exit "$TABLET" >/dev/null 2>&1 || true
tablet 'systemctl kexec' >/dev/null 2>&1 || true
ssh "${SSH_OPTS[@]}" -O exit "$TABLET" >/dev/null 2>&1 || true

log "waiting for the tablet over USB"
for _ in $(seq 1 60); do
	sleep 5
	if tablet true 2>/dev/null; then break; fi
done
tablet true 2>/dev/null || die "the tablet did not come back over USB within 5 minutes. Hold the power button ~30 s to reboot into the stock kernel"
verify_booted
log "trial ok. Next: bootstrap.sh (keys), then install-kernel.sh --persist"
