# The bundle's kernel: usertam/remarkable2's build of reMarkable's 5.4.70 tree
# (zero-sugar_defconfig, which has neither netfilter nor TUN), with every
# option in kernel-required.txt forced BUILT IN and the build failing if one is
# not. Consumed from the flake input and overridden, never copied: that repo
# carries no licence.
{
  lib,
  # usertam/remarkable2's kernel derivation, built in the static cross set.
  base,
}:

let
  required = lib.filter (l: l != "" && !lib.hasPrefix "#" l) (
    map lib.trim (lib.splitString "\n" (builtins.readFile ./kernel-required.txt))
  );
  enables = lib.concatMapStringsSep " " (o: "--enable CONFIG_${o}") required;
in
base.overrideAttrs (prev: {
  # Appended to upstream's postConfigure, which installs the defconfig and
  # its own additions. olddefconfig, not oldconfig: new symbols take their
  # defaults instead of prompting a sandbox with no stdin.
  postConfigure = prev.postConfigure + ''
    scripts/config --file $buildRoot/.config ${enables}
    make "''${makeFlags[@]}" olddefconfig

    # scripts/config drops an option whose dependencies are unmet without a
    # word, and olddefconfig can demote one to =m. Either would leave the
    # firewall a module that might not load.
    missing=
    for o in ${lib.concatStringsSep " " required}; do
      grep -qx "CONFIG_$o=y" $buildRoot/.config || missing="$missing $o"
    done
    if [ -n "$missing" ]; then
      echo "kernel-required.txt: not built in (=y):$missing" >&2
      exit 1
    fi
  '';

  postInstall = (prev.postInstall or "") + ''
    cp $buildRoot/.config $out/config
  '';

  passthru = prev.passthru // {
    sourceRev = base.src.rev;
    requiredOptions = required;
  };
})
