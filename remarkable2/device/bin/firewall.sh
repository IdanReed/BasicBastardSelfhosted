#!/bin/sh
# rm-lockdown egress firewall: Wi-Fi carries tailscaled and nothing else.
#
#   firewall.sh render     print the ruleset for the current env
#   firewall.sh load       load it atomically, record its fingerprint, let Wi-Fi up
#   firewall.sh check      exit 0 iff the table is loaded and matches the fingerprint
#   firewall.sh verify     check, and force Wi-Fi off if it fails
#   firewall.sh radio-off  force Wi-Fi off (the fail-closed action)
#
# Policy (table inet rm_lockdown; every chain policy drop):
#   - lo and USB_IF (the cable: SSH and the stock web UI) are open both ways.
#     Physical access is the recovery path and must never depend on this file.
#   - TAILNET_IF out: SERVICES_TAILNET_IP on SERVICES_TCP_PORTS only. In: SSH.
#   - WAN_IF out: DHCP, then ONLY sockets owned by gid TAILSCALE_GID (tailscaled):
#     TLS + STUN to the VPS, and WireGuard from its fixed port to any peer.
#     Optionally NTP from NTP_USER to NTP_IPS. No DNS at all — the names the
#     tablet needs are pinned in /etc/hosts (hosts.sh).
#   - Everything else is counted, logged (rate-limited) and dropped.
#
# Owner matching is by gid because nftables on 5.4 has no cgroupv2 match. Every
# process on the tablet runs as root, so this stops the stock software's normal
# traffic (cloud, telemetry, updates), not a root process that sets out to
# impersonate tailscaled.
#
# Fail-closed: stopping the unit leaves the rules in place; a failed load, a
# missing table or a changed one turns the radio off and unloads the Wi-Fi
# driver, and the modprobe gate (wifi-gate.sh) refuses to load it back until a
# good load. The same script runs unmodified in tests/suites/remarkable-lockdown.nix.
set -eu

# systemd hands units a minimal PATH, so nothing may run before this line;
# /sbin is where a split-/usr tablet keeps modprobe.
case $0 in */*) here=${0%/*} ;; *) here=. ;; esac
PATH="$here:$PATH:/usr/sbin:/usr/bin:/sbin:/bin"
# shellcheck source=lib.sh
. "$here/lib.sh"

FAMILY=inet
TABLE=rm_lockdown

# The live listing minus its counter values, so the fingerprint survives
# traffic but not a rule change.
listing() {
	nft list table "$FAMILY" "$TABLE" | sed -E 's/counter packets [0-9]+ bytes [0-9]+/counter/g'
}

fingerprint() { listing | sha256sum | cut -d' ' -f1; }

render() {
	ports=$(echo "$SERVICES_TCP_PORTS" | sed -E 's/^ +//; s/ +$//; s/ +/, /g')
	wan=\"$WAN_IF\"
	tun=\"$TAILNET_IF\"
	usb=\"$USB_IF\"
	gid=$TAILSCALE_GID

	ntp_rule=
	if [ -n "$NTP_IPS" ]; then
		ntp_uid=$(grep "^$NTP_USER:" /etc/passwd 2>/dev/null | cut -d: -f3 || true)
		if rml_is_uint "${ntp_uid:-}"; then
			ntp_set=$(echo "$NTP_IPS" | sed -E 's/^ +//; s/ +$//; s/ +/, /g')
			ntp_rule="		oifname $wan meta skuid $ntp_uid ip daddr { $ntp_set } udp dport 123 accept comment \"rm-lockdown: ntp\""
		else
			rml_log "NTP_IPS set but user $NTP_USER has no static uid in /etc/passwd; no NTP rule"
		fi
	fi

	vps6_out=
	if [ -n "$VPS_IPV6" ]; then
		vps6_out="		oifname $wan meta skgid $gid ip6 daddr $VPS_IPV6 tcp dport 443 accept comment \"rm-lockdown: control + derp (v6)\"
		oifname $wan meta skgid $gid ip6 daddr $VPS_IPV6 udp dport 3478 accept comment \"rm-lockdown: stun (v6)\""
	fi

	cat <<EOF
# Rendered by firewall.sh from $RM_LOCKDOWN_ENV. Do not edit; edit the env.
# Create-then-delete makes the load one atomic replacement whether or not the
# table exists yet.
table $FAMILY $TABLE
delete table $FAMILY $TABLE

table $FAMILY $TABLE {
	chain input {
		type filter hook input priority filter; policy drop;
		iifname "lo" accept
		ct state established,related accept
		iifname $usb accept comment "rm-lockdown: usb recovery path"
		iifname $tun tcp dport $TAILNET_SSH_PORT accept comment "rm-lockdown: tailnet ssh"
		iifname $wan udp sport 67 udp dport 68 accept comment "rm-lockdown: dhcp"
		iifname $wan udp dport $TAILSCALE_PORT accept comment "rm-lockdown: wireguard"
		iifname $wan icmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept comment "rm-lockdown: ipv6 nd"
		limit rate 6/minute log prefix "rm-lockdown in: "
		counter drop comment "rm-lockdown: ingress drop"
	}

	chain output {
		type filter hook output priority filter; policy drop;
		oifname "lo" accept
		ct state established,related accept
		oifname $usb accept comment "rm-lockdown: usb recovery path"
		oifname $tun ip daddr $SERVICES_TAILNET_IP tcp dport { $ports } accept comment "rm-lockdown: services vm"
		oifname $wan udp sport 68 udp dport 67 accept comment "rm-lockdown: dhcp"
		oifname $wan meta skgid $gid ip daddr $VPS_IPV4 tcp dport 443 accept comment "rm-lockdown: control + derp"
		oifname $wan meta skgid $gid ip daddr $VPS_IPV4 udp dport 3478 accept comment "rm-lockdown: stun"
$vps6_out
		oifname $wan meta skgid $gid udp sport $TAILSCALE_PORT accept comment "rm-lockdown: wireguard"
$ntp_rule
		oifname $wan icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert, mld2-listener-report } accept comment "rm-lockdown: ipv6 nd"
		limit rate 6/minute log prefix "rm-lockdown out: "
		counter drop comment "rm-lockdown: egress drop"
	}

	chain forward {
		type filter hook forward priority filter; policy drop;
		counter drop comment "rm-lockdown: forward drop"
	}
}
EOF
}

radio_off() {
	mkdir -p "$RM_LOCKDOWN_STATE"
	: >"$RM_LOCKDOWN_STATE/radio-off"
	if command -v rfkill >/dev/null 2>&1; then
		rfkill block wlan 2>/dev/null || true
	fi
	ip link set dev "$WAN_IF" down 2>/dev/null || true
	if [ -n "$WIFI_MODULE" ]; then
		modprobe -r "$WIFI_MODULE" 2>/dev/null || true
	fi
	rml_log "Wi-Fi forced off ($WAN_IF${WIFI_MODULE:+, $WIFI_MODULE unloaded})"
}

radio_on() {
	if [ -e "$RM_LOCKDOWN_STATE/radio-off" ]; then
		if command -v rfkill >/dev/null 2>&1; then
			rfkill unblock wlan 2>/dev/null || true
		fi
		rm -f "$RM_LOCKDOWN_STATE/radio-off"
	fi
	# Through the gate, which now passes: this is how the driver comes up at
	# boot after udev's earlier attempt was refused.
	if [ -n "$WIFI_MODULE" ]; then
		modprobe "$WIFI_MODULE" 2>/dev/null || rml_log "warning: could not load $WIFI_MODULE"
	fi
	ip link set dev "$WAN_IF" up 2>/dev/null || true
}

check() {
	[ -r "$RM_LOCKDOWN_STATE/fingerprint" ] || return 1
	nft list table "$FAMILY" "$TABLE" >/dev/null 2>&1 || return 1
	[ "$(fingerprint)" = "$(cat "$RM_LOCKDOWN_STATE/fingerprint")" ]
}

load() {
	rendered="$RM_LOCKDOWN_STATE/ruleset.nft"
	render >"$rendered.tmp"
	if ! nft -c -f "$rendered.tmp" || ! nft -f "$rendered.tmp"; then
		radio_off
		rml_die "ruleset failed to load; Wi-Fi stays off"
	fi
	mv "$rendered.tmp" "$rendered"
	fingerprint >"$RM_LOCKDOWN_STATE/fingerprint"
	check || {
		radio_off
		rml_die "ruleset loaded but does not verify; Wi-Fi stays off"
	}
	radio_on
	rml_log "loaded ($(cut -c1-12 "$RM_LOCKDOWN_STATE/fingerprint"))"
}

lock() {
	if command -v flock >/dev/null 2>&1; then
		exec 9>"$RM_LOCKDOWN_STATE/lock"
		flock 9
	fi
}

cmd=${1:-}
mkdir -p "$RM_LOCKDOWN_STATE"
chmod 700 "$RM_LOCKDOWN_STATE"
case $cmd in
render)
	rml_load_env
	render
	;;
load)
	lock
	if ! (rml_load_env) 2>/dev/null; then
		rml_load_env_lenient
		radio_off
		(rml_load_env) # reprint the reason
		exit 1
	fi
	rml_load_env
	load
	;;
check)
	rml_load_env_lenient
	check
	;;
verify)
	lock
	rml_load_env_lenient
	if ! check; then
		radio_off
		rml_die "table missing or changed since load"
	fi
	;;
radio-off)
	lock
	rml_load_env_lenient
	radio_off
	;;
*)
	sed -n '2,8p' "$0" >&2
	exit 2
	;;
esac
