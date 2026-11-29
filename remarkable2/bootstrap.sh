#!/usr/bin/env bash
# The tablet's one-time credentials, delivered in one USB session. After this
# nothing on the tablet needs re-keying: the tailnet node key and the
# rmfakecloud device token do not expire (headscale node.expiry = 0; rmfakecloud
# device tokens carry no expiry). Revocation is `headscale nodes delete` — the
# tablet reaches rmfakecloud only over the tailnet, so that one command cuts
# both.
#
#   remarkable2/bootstrap.sh [--pubkey FILE] [--vps HOST] [ssh|proxy|tailnet|all]
#
#   ssh      append --pubkey to the tablet's /home/root/.ssh/authorized_keys.
#            The intended key is the `remarkable` SSH identity, which does not
#            exist until its private half is added with sopsedit (CLAUDE.md,
#            "To add identity foo"); any public key works meanwhile.
#   proxy    mint the proxy certificate on this machine's tmpfs (mkcerts.sh:
#            the CA key is destroyed after signing), install it and the CA on
#            the tablet, mark the notebooks unsynced (rmfakecloud's fixsync,
#            after a backup of their metadata) and print the pairing step.
#   tailnet  a single-use, 15-minute, tag:remarkable preauth key, piped from
#            the VPS straight into a file on the tablet's tmpfs /run and
#            deleted after `tailscale up`. It never touches this machine's disk.
#            The key carries the tag: headscale refuses --advertise-tags from a
#            node registering with a tag-only key, so the flag is not passed.
#   all      ssh (when --pubkey is given), proxy, tailnet — the default.
#
# tailnet needs the lockdown running on the bundle's kernel (install.sh,
# install-kernel.sh) and tag:remarkable in headscale-vps/policy.hujson's
# tagOwners. --vps is an ssh host with sudo for `headscale` (default: vps).
set -euo pipefail
. "$(dirname "$0")/lib-desktop.sh"

pubkey='' vps=vps step=all
while (($#)); do
	case $1 in
	--pubkey) pubkey=$2 && shift ;;
	--vps) vps=$2 && shift ;;
	--tablet) TABLET=$2 && shift ;;
	ssh | proxy | tailnet | all) step=$1 ;;
	*) die "unknown argument: $1 (see the header of $0)" ;;
	esac
	shift
done

conf=/home/root/.config/rm-lockdown
tablet_reachable

do_ssh() {
	[[ -r $pubkey ]] || die "--pubkey FILE is required for the ssh step"
	local key
	key=$(head -n1 "$pubkey")
	[[ $key == ssh-* || $key == ecdsa-* ]] || die "$pubkey is not an OpenSSH public key"
	printf '%s\n' "$key" | tablet 'umask 077; mkdir -p /home/root/.ssh; k=$(cat); f=/home/root/.ssh/authorized_keys
		touch "$f"; grep -qxF "$k" "$f" && echo "key already present" >&2 || { printf "%s\n" "$k" >>"$f"; echo "CHANGE: $f" >&2; }'
	log "ssh: key installed. Check a login with it before relying on it"
}

do_proxy() {
	tablet '[ -x /opt/rm-lockdown/bin/rm-proxy ]' || die "install the userland first (install.sh)"
	local d
	d=$(mktemp -d "${XDG_RUNTIME_DIR:?needs a tmpfs XDG_RUNTIME_DIR}/rm2-certs.XXXXXX")
	"$RM2_DIR/mkcerts.sh" "$d"
	tar -C "$d" -cf - ca.crt proxy.key proxy.bundle.crt |
		tablet "umask 077 && mkdir -p $conf/proxy && tar -C $conf/proxy -xf - && chmod 600 $conf/proxy/*"
	if command -v shred >/dev/null; then shred -u "$d"/*; fi
	rm -rf "$d"
	log "proxy: certificate installed (CA key destroyed on this machine)"

	# The CA into the trust store, and the proxy (re)started: install.sh's
	# installer does both; re-running it is the one path for either.
	tablet "mkdir -p /usr/local/share/ca-certificates && cp $conf/proxy/ca.crt /usr/local/share/ca-certificates/rm-lockdown-proxy-ca.crt && update-ca-certificates >/dev/null && systemctl restart rm-lockdown-proxy.service"

	# Before xochitl first meets the new cloud: mark every notebook unsynced, so
	# the first sync uploads them instead of deleting them. A tarball of the
	# metadata goes first.
	tablet "set -e; d=/home/root/.local/share/remarkable/xochitl; b=$conf/metadata-backup-\$(date +%Y%m%dT%H%M%S).tar
		systemctl stop xochitl
		(cd \$d && ls *.metadata >/dev/null 2>&1 && tar -cf \$b *.metadata) || true
		grep -l '\"synced\": true' \$d/*.metadata 2>/dev/null | xargs -r sed -i 's/\"synced\": true/\"synced\": false/'
		systemctl start xochitl
		echo \"metadata backup: \$b\" >&2"

	cat >&2 <<'EOF'

==> Pair the tablet with rmfakecloud (the one manual step):
    1. On a tailnet browser, open https://rmfakecloud.svc.idanreed.com, log in,
       open Code, press Generate Code.
    2. On the tablet: Menu > General > Account > Setup Account; enter the code.
       (It is single-use and lives only long enough to type it.)
    3. Menu > Storage > Check Sync.
EOF
}

do_tailnet() {
	tablet '/opt/rm-lockdown/bin/firewall.sh check' || die "the firewall is not loaded on the tablet (bundle kernel booted? install.sh run?)"
	tablet 'systemctl is-active --quiet rm-lockdown-tailscaled.service' || die "rm-lockdown-tailscaled is not running"
	local state
	state=$(tablet "/opt/rm-lockdown/bin/tailscale status --json 2>/dev/null" | sed -n 's/.*"BackendState": *"\([^"]*\)".*/\1/p' || true)
	[[ $state != Running ]] || die "the tablet is already on the tailnet; to re-key, delete the node in headscale and log it out first"

	log "tailnet: minting a single-use preauth key on $vps and joining"
	# The key goes VPS -> this pipe -> the tablet's tmpfs, and is shredded there.
	ssh "$vps" 'sudo headscale preauthkeys create --tags tag:remarkable --expiration 15m --output json' |
		sed -n 's/.*"key": *"\([^"]*\)".*/\1/p' |
		tablet 'umask 077; k=/run/rm-lockdown/authkey; cat > $k; [ -s $k ] || { echo "no key received" >&2; rm -f $k; exit 1; }'
	tablet '/opt/rm-lockdown/bin/tailscale up --login-server=https://headscale.idanreed.com --auth-key=file:/run/rm-lockdown/authkey \
			--hostname=remarkable --accept-dns=false --netfilter-mode=off; rc=$?
		/opt/rm-lockdown/bin/rm -f /run/rm-lockdown/authkey; exit $rc'
	tablet '/opt/rm-lockdown/bin/tailscale status' >&2
	tablet '/opt/rm-lockdown/bin/curl -fsS --cacert /etc/ssl/certs/ca-certificates.crt -o /dev/null -w "rmfakecloud over the tailnet: HTTP %{http_code}\n" https://rmfakecloud.svc.idanreed.com/health' >&2 ||
		log "warning: rmfakecloud did not answer over the tailnet yet (ACL? policy.hujson needs tag:remarkable -> services-vm:443)"
}

case $step in
ssh) do_ssh ;;
proxy) do_proxy ;;
tailnet) do_tailnet ;;
all)
	[[ -z $pubkey ]] || do_ssh
	do_proxy
	do_tailnet
	;;
esac
