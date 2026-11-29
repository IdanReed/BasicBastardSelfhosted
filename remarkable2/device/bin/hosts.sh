#!/bin/sh
# The managed /etc/hosts block: reMarkable's cloud names to the local proxy,
# the two names the lockdown needs to their fixed addresses. Wi-Fi has no DNS,
# so these entries are the only way any of them resolve.
#
#   hosts.sh sync     write the block (idempotent; only rewrites on a change)
#   hosts.sh remove   take it out
#
# The cloud names are rmfakecloud-proxy's installer list
# (github.com/ddvk/rmfakecloud-proxy scripts/installer.sh, patch_hosts), a
# superset of the rmfakecloud setup guide's. A name not on it is not
# redirected: it fails to resolve, and the firewall drops it either way.
set -eu
# systemd hands units a minimal PATH, so nothing may run before this line;
# /sbin is where a split-/usr tablet keeps modprobe.
case $0 in */*) here=${0%/*} ;; *) here=. ;; esac
PATH="$here:$PATH:/usr/sbin:/usr/bin:/sbin:/bin"
# shellcheck source=lib.sh
. "$here/lib.sh"
rml_load_env

BEGIN="# rm-lockdown start (managed by /opt/rm-lockdown/bin/hosts.sh; edits are replaced)"
END="# rm-lockdown end"

CLOUD_NAMES="
hwr-production-dot-remarkable-production.appspot.com
service-manager-production-dot-remarkable-production.appspot.com
local.appspot.com
my.remarkable.com
ping.remarkable.com
internal.cloud.remarkable.com
eu.tectonic.remarkable.com
backtrace-proxy.cloud.remarkable.engineering
dev.ping.remarkable.com
dev.tectonic.remarkable.com
dev.internal.cloud.remarkable.com
eu.internal.tctn.cloud.remarkable.com
webapp-prod.cloud.remarkable.engineering
"

block() {
	echo "$BEGIN"
	for n in $CLOUD_NAMES; do echo "127.0.0.1 $n"; done
	echo "$VPS_IPV4 $HEADSCALE_HOST"
	[ -z "$VPS_IPV6" ] || echo "$VPS_IPV6 $HEADSCALE_HOST"
	echo "$SERVICES_TAILNET_IP $RMFAKECLOUD_HOST"
	echo "$END"
}

without_block() {
	[ -e "$HOSTS_FILE" ] || return 0
	sed '/^# rm-lockdown start/,/^# rm-lockdown end$/d' "$HOSTS_FILE"
}

write_if_changed() {
	tmp="$HOSTS_FILE.rm-lockdown.tmp"
	cat >"$tmp"
	if [ -e "$HOSTS_FILE" ] && [ "$(sha256sum <"$tmp")" = "$(sha256sum <"$HOSTS_FILE")" ]; then
		rm -f "$tmp"
		return 0
	fi
	# In place, not a rename: keeps the inode and mode of whatever is there.
	cat "$tmp" >"$HOSTS_FILE"
	rm -f "$tmp"
	rml_log "CHANGE: $HOSTS_FILE"
}

case ${1:-} in
sync)
	if grep -q '^# rmfake_start' "$HOSTS_FILE" 2>/dev/null; then
		rml_log "warning: $HOSTS_FILE also has rmfakecloud-proxy's own block; remove it (its installer's uninstall does)"
	fi
	{ without_block; block; } | write_if_changed
	;;
remove)
	without_block | write_if_changed
	;;
*)
	sed -n '6,7p' "$0" >&2
	exit 2
	;;
esac
