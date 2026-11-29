# shellcheck shell=bash
# Sourced by the desktop-side scripts (probe, install, install-kernel,
# bootstrap): the tablet SSH connection, the pin, the bundle.

RM2_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TABLET=${TABLET:-root@10.11.99.1}

log() { echo "==> $*" >&2; }
die() {
	echo "ERROR: $*" >&2
	exit 1
}

# One multiplexed connection, so a tablet that still has only its stock root
# password asks for it once per script rather than once per command.
RM2_CTL=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/rm2-ssh.XXXXXX")
# ServerAlive: a master left over from before a reboot dies in ~15 s instead
# of hanging every later command.
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$RM2_CTL/%C" -o ControlPersist=300 -o ConnectTimeout=10
	-o ServerAliveInterval=5 -o ServerAliveCountMax=3)
BUNDLE_TMP=
rm2_cleanup() {
	ssh "${SSH_OPTS[@]}" -O exit "$TABLET" >/dev/null 2>&1 || true
	rm -rf "$RM2_CTL"
	[[ -z $BUNDLE_TMP ]] || rm -rf "$BUNDLE_TMP"
}
trap rm2_cleanup EXIT

tablet() { ssh "${SSH_OPTS[@]}" "$TABLET" "$@"; }

tablet_reachable() {
	tablet true 2>/dev/null || die "cannot reach $TABLET over SSH (USB cable connected? stock root password is in Settings > Help > About)"
}

# What the tablet reports as its firmware version. probe.sh prints the same
# value, so the pin can be filled from its output.
tablet_firmware() {
	tablet 'v=$(sed -n "s/^REMARKABLE_RELEASE_VERSION=//p" /usr/share/remarkable/update.conf 2>/dev/null); [ -n "$v" ] || v=$(cat /etc/version 2>/dev/null); echo "${v:-unknown}"'
}

load_pin() {
	# shellcheck source=pin
	. "$RM2_DIR/pin"
	local unset=()
	for k in FIRMWARE_VERSION STOCK_KERNEL_RELEASE DTB_NAME; do
		[[ ${!k:-UNSET} != UNSET ]] || unset+=("$k")
	done
	((${#unset[@]} == 0)) || die "remarkable2/pin has unset values (${unset[*]}): run probe.sh and fill them in first"
}

# Firmware must be the pinned one; the kernel the pinned stock one or the
# bundle's own.
check_pin() {
	local fw rel
	fw=$(tablet_firmware)
	rel=$(tablet uname -r)
	[[ $fw == "$FIRMWARE_VERSION" ]] || die "tablet firmware is '$fw', pin says '$FIRMWARE_VERSION'. A different firmware needs a new probe, pin and (maybe) kernel"
	[[ $rel == "$STOCK_KERNEL_RELEASE" || $rel == "$BUNDLE_KERNEL_RELEASE" ]] ||
		die "tablet runs kernel '$rel': neither the pinned stock '$STOCK_KERNEL_RELEASE' nor the bundle's '$BUNDLE_KERNEL_RELEASE'"
	log "tablet: firmware $fw, kernel $rel (pin ok)"
}

# Unpack and verify the bundle into $BUNDLE_DIR; sets BUNDLE_* from VERSION.
open_bundle() {
	local tarball=$1
	[[ -r $tarball ]] || die "no bundle at $tarball (nix build .#remarkable2-bundle)"
	if [[ -r $tarball.sha256 ]]; then
		(cd "$(dirname "$tarball")" && sha256sum -c --quiet "$(basename "$tarball").sha256") || die "bundle checksum mismatch"
	fi
	BUNDLE_TMP=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/rm2-bundle.XXXXXX")
	tar -C "$BUNDLE_TMP" -xJf "$tarball"
	BUNDLE_DIR=$BUNDLE_TMP/rm-lockdown
	(cd "$BUNDLE_DIR" && sha256sum -c --quiet MANIFEST.sha256) || die "bundle contents do not match its manifest"
	# shellcheck source=/dev/null
	. "$BUNDLE_DIR/VERSION"
	log "bundle: kernel $BUNDLE_KERNEL_RELEASE (source $BUNDLE_KERNEL_SOURCE_REV), built $BUNDLE_STAMP"
}

# Stream a local directory's contents into a tablet directory as plain tar —
# the tablet's tar need not understand xz.
push_dir() {
	local src=$1 dest=$2
	tar -C "$src" -cf - . | tablet "mkdir -p '$dest' && tar -C '$dest' -xf -"
}

default_bundle() { echo "$RM2_DIR/../result/remarkable2-bundle.tar.xz"; }
