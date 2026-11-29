#!/bin/sh
# Tablet side of install.sh: put the userland in place and turn the lockdown on.
# Never touches the kernel (install-kernel.sh does) or anything under
# /home/root/.local (the notebooks).
#
#   rm-lockdown-install.sh install <staging-dir> [--allow-radio-off]
#   rm-lockdown-install.sh uninstall [--purge]
#
# install is idempotent. It refuses a kernel without nf_tables unless
# --allow-radio-off: on such a kernel the firewall cannot load, so the
# fail-closed path turns Wi-Fi off and keeps it off until the bundle's kernel
# runs. The USB cable keeps working either way.
#
# Rootfs paths (/opt, /etc) are replaced by every firmware update; /home is not.
# Re-run install after an update — the env, tailscale identity and proxy
# certificate on /home carry over.
set -eu

OPT=/opt/rm-lockdown
CONF=/home/root/.config/rm-lockdown
UNITS="rm-lockdown-firewall.service rm-lockdown-radio-off.service rm-lockdown-verify.service rm-lockdown-verify.timer rm-lockdown-tailscaled.service rm-lockdown-proxy.service"
ENABLE="rm-lockdown-firewall.service rm-lockdown-verify.timer rm-lockdown-tailscaled.service rm-lockdown-proxy.service"
CA_DEST=/usr/local/share/ca-certificates/rm-lockdown-proxy-ca.crt

log() { echo "rm-lockdown-install: $*" >&2; }
die() {
	log "ERROR: $*"
	exit 1
}

[ "$(id -u)" = 0 ] || die "run as root"

remounted=
rootfs_rw() {
	if grep -Eq '^[^ ]+ / [^ ]+ ([^ ,]+,)*ro[, ]' /proc/mounts; then
		mount -o remount,rw / || die "cannot remount / read-write"
		remounted=1
	fi
}
rootfs_restore() {
	[ -z "$remounted" ] || mount -o remount,ro / || log "warning: could not remount / read-only"
}

nf_tables_ok() { "$1/bin/nft" list tables >/dev/null 2>&1; }

do_install() {
	staging=$1
	allow_radio_off=$2
	src=$staging/opt/rm-lockdown
	[ -x "$src/bin/nft" ] || die "$src is not an rm-lockdown userland"
	[ -r "$CONF/env" ] || die "$CONF/env is missing (install.sh writes it)"

	if ! nf_tables_ok "$src"; then
		[ -n "$allow_radio_off" ] || die "the running kernel ($(uname -r)) has no nf_tables: the firewall cannot load and Wi-Fi would stay off. Boot the bundle's kernel first (install-kernel.sh), or pass --allow-radio-off"
		log "kernel $(uname -r) has no nf_tables: Wi-Fi goes off now and stays off until the bundle's kernel boots"
	fi

	# A group or user that already has the tailscaled gid would be let out onto
	# Wi-Fi with it.
	gid=$(RM_LOCKDOWN_ENV=$CONF/env sh -c ". '$src/bin/lib.sh'; rml_load_env; echo \$TAILSCALE_GID")
	if cut -d: -f3 /etc/group | grep -qx "$gid" || cut -d: -f4 /etc/passwd | grep -qx "$gid"; then
		die "gid $gid already belongs to a group or user on this tablet; set TAILSCALE_GID in $CONF/env to a free one"
	fi

	# The userland is ~60 MB (tailscaled alone ~36) on a small rootfs; the old
	# copy is still there while the new one lands.
	need=$(du -sk "$src" | cut -f1)
	free=$(df -k / | awk 'NR==2 {print $4}')
	[ "$free" -gt $((need + 8192)) ] || die "rootfs has ${free}k free; the userland needs ${need}k plus headroom"

	rootfs_rw
	trap rootfs_restore EXIT

	rm -rf "$OPT.new"
	cp -a "$src" "$OPT.new"
	rm -rf "$OPT.old"
	[ ! -e "$OPT" ] || mv "$OPT" "$OPT.old"
	mv "$OPT.new" "$OPT"
	rm -rf "$OPT.old"
	log "CHANGE: $OPT"

	for u in $UNITS; do cp "$OPT/systemd/$u" "/etc/systemd/system/$u"; done
	mkdir -p /etc/modprobe.d
	cp "$OPT/modprobe.d/rm-lockdown.conf" /etc/modprobe.d/rm-lockdown.conf

	RM_LOCKDOWN_ENV=$CONF/env "$OPT/bin/hosts.sh" sync

	if [ -r "$CONF/proxy/ca.crt" ]; then
		mkdir -p "$(dirname "$CA_DEST")"
		cp "$CONF/proxy/ca.crt" "$CA_DEST"
		update-ca-certificates >/dev/null 2>&1 || log "warning: update-ca-certificates failed"
	fi

	# Mask the updater(s). Recorded so uninstall unmasks exactly these.
	updaters=$(RM_LOCKDOWN_ENV=$CONF/env sh -c ". '$OPT/bin/lib.sh'; rml_load_env; echo \$UPDATER_UNITS")
	: >"$CONF/masked-units"
	for u in $updaters; do
		if systemctl cat "$u" >/dev/null 2>&1 || [ -L "/etc/systemd/system/$u" ]; then
			systemctl stop "$u" 2>/dev/null || true
			systemctl mask "$u" >/dev/null
			echo "$u" >>"$CONF/masked-units"
			log "masked $u"
		else
			log "warning: updater unit $u does not exist (probe.sh lists the candidates)"
		fi
	done

	systemctl daemon-reload
	# shellcheck disable=SC2086
	systemctl enable $ENABLE >/dev/null 2>&1

	if systemctl restart rm-lockdown-firewall.service; then
		systemctl start rm-lockdown-verify.timer
		systemctl restart rm-lockdown-tailscaled.service
		systemctl restart rm-lockdown-proxy.service
		log "lockdown active"
	else
		log "firewall did not load; Wi-Fi is off (journalctl -u rm-lockdown-firewall)"
	fi
	for u in $ENABLE; do log "$u: $(systemctl is-active "$u" 2>/dev/null || true)"; done
}

do_uninstall() {
	purge=$1
	if [ -e /boot/zImage.stock ]; then
		log "warning: the bundle's kernel is persisted (/boot/zImage.stock exists). Without this userland it runs Wi-Fi unfiltered; install-kernel.sh --restore-stock puts the stock kernel back"
	fi
	rootfs_rw
	trap rootfs_restore EXIT
	for u in rm-lockdown-proxy.service rm-lockdown-tailscaled.service rm-lockdown-verify.timer rm-lockdown-firewall.service; do
		systemctl disable --now "$u" >/dev/null 2>&1 || true
	done
	if [ -r "$CONF/masked-units" ]; then
		while read -r u; do [ -z "$u" ] || systemctl unmask "$u" >/dev/null 2>&1 || true; done <"$CONF/masked-units"
		rm -f "$CONF/masked-units"
	fi
	for u in $UNITS; do rm -f "/etc/systemd/system/$u"; done
	rm -f /etc/modprobe.d/rm-lockdown.conf
	if [ -x "$OPT/bin/hosts.sh" ] && [ -r "$CONF/env" ]; then
		RM_LOCKDOWN_ENV=$CONF/env "$OPT/bin/hosts.sh" remove || true
	fi
	if [ -e "$CA_DEST" ]; then
		rm -f "$CA_DEST"
		update-ca-certificates --fresh >/dev/null 2>&1 || true
	fi
	if [ -x "$OPT/bin/nft" ]; then
		"$OPT/bin/nft" delete table inet rm_lockdown 2>/dev/null || true
	fi
	rm -rf /run/rm-lockdown
	command -v rfkill >/dev/null 2>&1 && rfkill unblock wlan 2>/dev/null || true
	"$OPT/bin/rfkill" unblock wlan 2>/dev/null || true
	modprobe brcmfmac 2>/dev/null || true
	systemctl daemon-reload
	rm -rf "$OPT"
	if [ -n "$purge" ]; then
		rm -rf "$CONF"
		log "purged $CONF (the tailnet identity is gone: re-joining needs bootstrap.sh)"
	fi
	log "uninstalled"
}

case ${1:-} in
install)
	[ -n "${2:-}" ] || die "usage: $0 install <staging-dir> [--allow-radio-off]"
	do_install "$2" "$([ "${3:-}" = --allow-radio-off ] && echo 1 || true)"
	;;
uninstall)
	do_uninstall "$([ "${2:-}" = --purge ] && echo 1 || true)"
	;;
*)
	sed -n '5,6p' "$0" >&2
	exit 2
	;;
esac
