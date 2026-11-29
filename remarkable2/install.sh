#!/usr/bin/env bash
# Install (or reinstall) the lockdown userland on the tablet over the USB
# cable. Never touches the kernel — install-kernel.sh does — and never the
# notebooks. Idempotent; re-run it after every firmware update.
#
#   remarkable2/install.sh [--bundle FILE] [--vps-ip IPV4] [--vps-ip6 IPV6]
#                          [--env FILE] [--allow-radio-off]
#   remarkable2/install.sh --uninstall [--purge]
#
#   --bundle FILE      default: result/remarkable2-bundle.tar.xz (nix build .#remarkable2-bundle)
#   --vps-ip IPV4      the VPS address for the firewall and /etc/hosts. Default:
#                      what headscale.idanreed.com resolves to here, used only
#                      when the tablet has no env yet.
#   --env FILE         push this env file instead (keys: device/bin/lib.sh)
#   --allow-radio-off  install on a kernel without nf_tables: Wi-Fi goes off
#                      and stays off until install-kernel.sh boots the bundle's
#
# Order on a fresh tablet: probe.sh, fill pin, (bootstrap.sh ssh), install.sh
# --allow-radio-off, install-kernel.sh, bootstrap.sh, install-kernel.sh --persist.
set -euo pipefail
. "$(dirname "$0")/lib-desktop.sh"

bundle=$(default_bundle)
vps_ip='' vps_ip6='' env_file='' allow='' uninstall='' purge=''
while (($#)); do
	case $1 in
	--bundle) bundle=$2 && shift ;;
	--vps-ip) vps_ip=$2 && shift ;;
	--vps-ip6) vps_ip6=$2 && shift ;;
	--env) env_file=$2 && shift ;;
	--allow-radio-off) allow=--allow-radio-off ;;
	--uninstall) uninstall=1 ;;
	--purge) purge=--purge ;;
	--tablet) TABLET=$2 && shift ;;
	*) die "unknown argument: $1 (see the header of $0)" ;;
	esac
	shift
done

tablet_reachable

if [[ -n $uninstall ]]; then
	tablet '[ -x /opt/rm-lockdown/bin/rm-lockdown-install.sh ]' || die "no rm-lockdown install on the tablet"
	# From a copy: uninstall deletes /opt/rm-lockdown.
	tablet "cp /opt/rm-lockdown/bin/rm-lockdown-install.sh /tmp/rm-lockdown-uninstall.sh && sh /tmp/rm-lockdown-uninstall.sh uninstall $purge; rc=\$?; rm -f /tmp/rm-lockdown-uninstall.sh; exit \$rc"
	exit 0
fi

load_pin
open_bundle "$bundle"
check_pin

conf=/home/root/.config/rm-lockdown
if [[ -n $env_file ]]; then
	[[ -r $env_file ]] || die "cannot read $env_file"
	env_content=$(cat "$env_file")
elif [[ -n $vps_ip ]] || ! tablet "[ -s $conf/env ]"; then
	if [[ -z $vps_ip ]]; then
		vps_ip=$(getent ahostsv4 headscale.idanreed.com | awk 'NR==1 {print $1}')
		[[ -n $vps_ip ]] || die "could not resolve headscale.idanreed.com; pass --vps-ip"
		log "VPS address: $vps_ip (resolved headscale.idanreed.com here)"
	fi
	env_content="# Written by install.sh. Keys and defaults: /opt/rm-lockdown/bin/lib.sh.
VPS_IPV4=$vps_ip${vps_ip6:+
VPS_IPV6=$vps_ip6}"
fi
if [[ -n ${env_content:-} ]]; then
	printf '%s\n' "$env_content" | tablet "umask 077 && mkdir -p $conf && cat > $conf/env.new && mv $conf/env.new $conf/env"
	log "CHANGE: $conf/env"
fi

staging=/home/root/.cache/rm-lockdown-staging
log "copying the userland to $staging"
tablet "rm -rf $staging && mkdir -p $staging"
tar -C "$BUNDLE_DIR" -cf - opt | tablet "tar -C $staging -xf -"
tablet "sh $staging/opt/rm-lockdown/bin/rm-lockdown-install.sh install $staging $allow; rc=\$?; rm -rf $staging; exit \$rc"
