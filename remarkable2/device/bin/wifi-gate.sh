#!/bin/sh
# modprobe.d `install` hook for the Wi-Fi driver (device/modprobe.d/rm-lockdown.conf):
# the driver loads only while the rm-lockdown table is loaded and matches its
# fingerprint. udev's attempt early in boot is refused; firewall.sh load brings
# the driver up once the rules are in.
#
#   install <module> /opt/rm-lockdown/bin/wifi-gate.sh <module> $CMDLINE_OPTS

# systemd hands units a minimal PATH, so nothing may run before this line;
# /sbin is where a split-/usr tablet keeps modprobe.
case $0 in */*) here=${0%/*} ;; *) here=. ;; esac
PATH="$here:$PATH:/usr/sbin:/usr/bin:/sbin:/bin"
if "$here/firewall.sh" check; then
	exec modprobe --ignore-install "$@"
fi
echo "rm-lockdown: refusing to load $1: firewall not loaded or changed" >&2
exit 1
