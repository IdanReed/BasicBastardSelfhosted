# The tree install.sh puts at /opt/rm-lockdown: the binaries the lockdown runs,
# device/ (scripts, units, the modprobe gate), and the kernel option list.
#
# `binPkgs` is the package set the binaries come from: usertam/remarkable2's
# static armv7l set for the tablet, or plain nixpkgs for the x86 test VM — the
# scripts and units are identical either way.
{
  lib,
  runCommand,
  binPkgs,
  rmfakecloud-proxy,
}:

let
  # package -> [ "binary" | "source:dest" ], copied out of ${package}/bin.
  bins = with binPkgs; {
    # .tailscaled-wrapped is the real binary (the wrapper is a script with a
    # store-path shebang, and only prepends iproute2/iptables to PATH, which
    # --netfilter-mode=off does not need). It is multicall: invoked as
    # `tailscale` it is the CLI, hence the symlink below.
    tailscale = [ ".tailscaled-wrapped:tailscaled" ];
    nftables = [ "nft" ];
    kexec-tools = [ "kexec" ];
    util-linux = [
      "rfkill"
      "flock"
      "setpriv"
    ];
    iproute2 = [ "ip" ];
    coreutils = [
      "cat"
      "chmod"
      "cp"
      "cut"
      "dirname"
      "id"
      "mkdir"
      "mktemp"
      "mv"
      "rm"
      "sha256sum"
      "sort"
      "tr"
      "uname"
    ];
    gnused = [ "sed" ];
    gnugrep = [ "grep" ];
    gzip = [ ".gzip-wrapped:gzip" ];
    curl = [ "curl" ];
  };

  copyBins = lib.concatStrings (
    lib.mapAttrsToList (
      pkg: names:
      lib.concatMapStrings (
        n:
        let
          parts = lib.splitString ":" n;
          from = lib.head parts;
          to = lib.last parts;
        in
        "put ${binPkgs.${pkg}}/bin ${from} ${to}\n"
      ) names
    ) bins
  );
in
runCommand "remarkable2-userland" { } ''
  bin=$out/opt/rm-lockdown/bin
  mkdir -p $bin

  # A same-directory symlink (coreutils' single binary) is kept a symlink, so
  # the multicall binary is copied once rather than once per name.
  put() {
    if [ -L "$1/$2" ] && [ "$(dirname "$(readlink "$1/$2")")" = . ]; then
      t=$(readlink "$1/$2")
      [ -e "$bin/$t" ] || cp "$1/$t" "$bin/$t"
      ln -s "$t" "$bin/$3"
    else
      cp -L "$1/$2" "$bin/$3"
    fi
  }
  ${copyBins}
  ln -s tailscaled $bin/tailscale
  cp -L ${lib.getExe rmfakecloud-proxy} $bin/rmfakecloud-proxy
  cp ${./device/bin}/* $bin/
  chmod 0555 $bin/*
  chmod 0444 $bin/lib.sh

  cp -r ${./device/systemd} $out/opt/rm-lockdown/systemd
  cp -r ${./device/modprobe.d} $out/opt/rm-lockdown/modprobe.d
  cp ${./device/env.example} $out/opt/rm-lockdown/env.example
  cp ${./kernel-required.txt} $out/opt/rm-lockdown/kernel-required.txt
''
