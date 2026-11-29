# shellcheck shell=sh disable=SC2034
# Sourced by every rm-lockdown script on the tablet: defaults, the env file,
# validation. POSIX sh only — the tablet's /bin/sh is not guaranteed to be bash.
#
# The env file is PARSED, never sourced: only the keys below are accepted, and
# a value is assigned without being expanded, so a tampered file cannot run
# code as root.

RM_LOCKDOWN_ENV=${RM_LOCKDOWN_ENV:-/home/root/.config/rm-lockdown/env}
RM_LOCKDOWN_STATE=${RM_LOCKDOWN_STATE:-/run/rm-lockdown}

# Defaults. The env file overrides any of them; VPS_IPV4 has no default and is
# required.
WAN_IF=wlan0
TAILNET_IF=tailscale0
USB_IF=usb0
# tailscaled runs with this gid and nothing else may egress Wi-Fi. No group
# entry is needed; install refuses a tablet where any group or user already
# has it.
TAILSCALE_GID=41641
TAILSCALE_PORT=41641
TAILSCALE_STATEDIR=/home/root/.config/rm-lockdown/tailscale
VPS_IPV4=
VPS_IPV6=
HEADSCALE_HOST=headscale.idanreed.com
# The services VM's tailnet address (headscale-vps/policy.hujson pins it).
SERVICES_TAILNET_IP=100.64.0.2
# Space-separated TCP ports the tablet may open on SERVICES_TAILNET_IP. 443 is
# Caddy, which fronts rmfakecloud.
SERVICES_TCP_PORTS=443
RMFAKECLOUD_HOST=rmfakecloud.svc.idanreed.com
TAILNET_SSH_PORT=22
# Space-separated NTP server ADDRESSES (Wi-Fi has no DNS). Empty means no NTP:
# the tablet keeps time on its RTC.
NTP_IPS=
NTP_USER=systemd-timesync
WIFI_MODULE=brcmfmac
HOSTS_FILE=/etc/hosts
PROXY_DIR=/home/root/.config/rm-lockdown/proxy
# Units install masks so nothing on the tablet can fetch a firmware update.
UPDATER_UNITS=update-engine.service

rml_log() { echo "rm-lockdown: $*" >&2; }
rml_die() {
	rml_log "ERROR: $*"
	exit 1
}

# The newline matters: an empty value must still be a line grep can match.
rml_match() { printf '%s\n' "$2" | grep -Eq "$1"; }

# Octets checked too: nft resolves anything it cannot parse as an address
# through DNS.
rml_is_ipv4() {
	rml_match '^([0-9]{1,3}\.){3}[0-9]{1,3}$' "$1" || return 1
	for o in $(echo "$1" | tr . ' '); do [ "$o" -le 255 ] || return 1; done
}
rml_is_ipv6() { rml_match '^[0-9A-Fa-f:]*:[0-9A-Fa-f:]*$' "$1"; }
rml_is_uint() { rml_match '^[0-9]+$' "$1"; }
rml_is_ifname() { rml_match '^[A-Za-z0-9_.-]{1,15}$' "$1"; }
rml_is_host() { rml_match '^[A-Za-z0-9.-]+$' "$1"; }
rml_is_path() { rml_match '^/[A-Za-z0-9_./-]*$' "$1"; }
rml_is_words() { rml_match "^($2)?( +$2)*$" "$1"; }

rml_read_env() {
	[ -r "$RM_LOCKDOWN_ENV" ] || rml_die "missing $RM_LOCKDOWN_ENV"
	while IFS= read -r line || [ -n "$line" ]; do
		case $line in '' | '#'*) continue ;; esac
		key=${line%%=*}
		val=${line#*=}
		[ "$key" != "$line" ] || rml_die "env: not KEY=VALUE: $line"
		case $val in
		\"*\")
			val=${val#\"}
			val=${val%\"}
			;;
		\'*\')
			val=${val#\'}
			val=${val%\'}
			;;
		esac
		case $key in
		WAN_IF | TAILNET_IF | USB_IF | TAILSCALE_GID | TAILSCALE_PORT | \
			TAILSCALE_STATEDIR | VPS_IPV4 | VPS_IPV6 | HEADSCALE_HOST | \
			SERVICES_TAILNET_IP | SERVICES_TCP_PORTS | RMFAKECLOUD_HOST | \
			TAILNET_SSH_PORT | NTP_IPS | NTP_USER | WIFI_MODULE | HOSTS_FILE | \
			PROXY_DIR | UPDATER_UNITS)
			eval "$key=\$val"
			;;
		*) rml_die "env: unknown key $key" ;;
		esac
	done <"$RM_LOCKDOWN_ENV"
}

rml_validate() {
	x=''
	for v in WAN_IF TAILNET_IF USB_IF; do
		eval "x=\$$v"
		rml_is_ifname "$x" || rml_die "$v is not an interface name: '$x'"
	done
	for v in TAILSCALE_GID TAILSCALE_PORT TAILNET_SSH_PORT; do
		eval "x=\$$v"
		rml_is_uint "$x" || rml_die "$v is not a number: '$x'"
	done
	[ "$TAILSCALE_GID" -gt 0 ] || rml_die "TAILSCALE_GID must not be 0 (root's group)"
	rml_is_ipv4 "$VPS_IPV4" || rml_die "VPS_IPV4 is required and must be an IPv4 address: '$VPS_IPV4'"
	[ -z "$VPS_IPV6" ] || rml_is_ipv6 "$VPS_IPV6" || rml_die "VPS_IPV6 is not an IPv6 address: '$VPS_IPV6'"
	rml_is_ipv4 "$SERVICES_TAILNET_IP" || rml_die "SERVICES_TAILNET_IP is not an IPv4 address"
	rml_is_words "$SERVICES_TCP_PORTS" '[0-9]+' && [ -n "$SERVICES_TCP_PORTS" ] ||
		rml_die "SERVICES_TCP_PORTS must be one or more ports"
	rml_is_words "$NTP_IPS" '([0-9]{1,3}\.){3}[0-9]{1,3}' || rml_die "NTP_IPS must be IPv4 addresses"
	for v in HEADSCALE_HOST RMFAKECLOUD_HOST; do
		eval "x=\$$v"
		rml_is_host "$x" || rml_die "$v is not a hostname: '$x'"
	done
	for v in TAILSCALE_STATEDIR HOSTS_FILE PROXY_DIR; do
		eval "x=\$$v"
		rml_is_path "$x" || rml_die "$v is not an absolute path: '$x'"
	done
	[ -z "$WIFI_MODULE" ] || rml_match '^[A-Za-z0-9_-]+$' "$WIFI_MODULE" || rml_die "WIFI_MODULE is not a module name"
	rml_is_words "$UPDATER_UNITS" '[A-Za-z0-9@_.-]+' || rml_die "UPDATER_UNITS must be unit names"
	rml_match '^[a-z_][a-z0-9_-]*$' "$NTP_USER" || rml_die "NTP_USER is not a user name"
}

rml_load_env() {
	rml_read_env
	rml_validate
}

# For the fail-closed path: the env may be the thing that is broken, and the
# radio must still go off. Falls back to the defaults on any error.
rml_load_env_lenient() {
	if (rml_load_env) 2>/dev/null; then
		rml_load_env
	else
		rml_log "env unreadable or invalid; using defaults"
	fi
}
