#!/usr/bin/env bash
# Phase 0: read-only report on a stock tablet, over the USB cable. Changes
# nothing on the tablet. The last block is the values remarkable2/pin needs.
#
#   remarkable2/probe.sh [root@10.11.99.1] > probe-report.txt
#
# Secrets are redacted on the tablet before anything is sent: xochitl.conf's
# device/user tokens and every Wi-Fi passphrase.
set -euo pipefail
. "$(dirname "$0")/lib-desktop.sh"
TABLET=${1:-$TABLET}

tablet_reachable
log "probing $TABLET (read-only)"

# The remote half is plain sh with nothing beyond what a stock tablet has; every
# command may be missing.
tablet sh -s <<'REMOTE'
section() { printf '\n===== %s =====\n' "$1"; }
run() { printf '$ %s\n' "$*"; sh -c "$*" 2>&1 || printf '(exit %s)\n' "$?"; }
have() { command -v "$1" >/dev/null 2>&1; }

section "identity"
run 'cat /sys/devices/soc0/machine; echo; cat /sys/devices/soc0/revision 2>/dev/null; echo'
run 'cat /etc/version'
run 'cat /usr/share/remarkable/update.conf'
run 'cat /etc/os-release'

section "kernel"
run 'uname -a'
run 'cat /proc/version'
run 'cat /proc/cmdline'
run 'ls -la /proc/config.gz'
run 'ls -la /boot'
run 'ls /lib/modules'
run 'lsmod'
run 'modprobe --version; ls -la "$(command -v modprobe)"'

section "storage"
run 'cat /proc/partitions'
have lsblk && run 'lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT,LABEL'
run 'cat /proc/mounts'
run 'df -h'

section "boot loader (A/B)"
if have fw_printenv; then run 'fw_printenv'; else echo "fw_printenv: absent"; fi
run 'ls -la /var/lib/uboot 2>/dev/null; ls -la /etc/fw_env.config 2>/dev/null; cat /etc/fw_env.config 2>/dev/null'

section "network"
run 'ip -o link'
run 'ip -o addr'
run 'cat /etc/resolv.conf'
run 'cat /etc/hosts'
run 'ls /lib/firmware/brcm 2>/dev/null | head -20'

section "units: network, wifi, update, ssh, time"
run 'systemctl list-unit-files --no-pager | grep -Ei "network|wpa|wifi|dhcp|connman|update|swupdate|engine|dropbear|ssh|time|ntp|xochitl|sync"'
run 'systemctl --failed --no-pager'
run 'systemctl cat dropbear.socket dropbear@.service 2>/dev/null | head -40'
run 'systemctl cat update-engine.service 2>/dev/null | head -30'

section "users and groups (names and ids only)"
run 'cut -d: -f1,3,4 /etc/passwd'
run 'cut -d: -f1,3 /etc/group'
run 'grep -E "^(systemd-timesync|systemd-network):" /etc/passwd'

section "tools present"
for b in sh bash busybox tar xz gzip openssl kexec rfkill nft iptables ip update-ca-certificates fw_printenv fw_setenv scp sftp-server flock setpriv sha256sum; do
	if have "$b"; then printf '%-24s %s\n' "$b" "$(command -v "$b")"; else printf '%-24s (absent)\n' "$b"; fi
done
run 'ls -la /usr/local/share/ca-certificates 2>/dev/null; ls /etc/ssl/certs 2>/dev/null | wc -l'

section "xochitl.conf (tokens and Wi-Fi secrets redacted)"
sed -E \
	-e 's/^(devicetoken|usertoken)=.*/\1=<redacted>/I' \
	-e 's/^([^=]*(pass|psk|key|secret|token)[^=]*)=.*/\1=<redacted>/I' \
	-e '/^\[wifinetworks\]/,/^\[/{/^\[/!s/=.*/=<redacted>/}' \
	/home/root/.config/remarkable/xochitl.conf 2>/dev/null || echo "(no xochitl.conf)"

section "pin (paste into remarkable2/pin after checking each)"
fw=$(sed -n 's/^REMARKABLE_RELEASE_VERSION=//p' /usr/share/remarkable/update.conf 2>/dev/null)
[ -n "$fw" ] || fw=$(cat /etc/version 2>/dev/null)
echo "FIRMWARE_VERSION=$fw"
echo "STOCK_KERNEL_RELEASE=$(uname -r)"
dtbs=$(ls /boot 2>/dev/null | grep '\.dtb$' | tr '\n' ' ')
echo "DTB_NAME=${dtbs:-UNSET}   # one name; check which the bootloader loads (fw_printenv)"
REMOTE
