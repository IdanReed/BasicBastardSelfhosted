# One reproducible tarball for the tablet: the userland, the kernel (image,
# device trees, modules, its .config), a VERSION file the desktop scripts read,
# and a sha256 manifest of every file in it.
#
#   result/remarkable2-bundle.tar.xz          what install.sh and install-kernel.sh take
#   result/remarkable2-bundle.tar.xz.sha256
{
  lib,
  runCommand,
  gnutar,
  xz,
  kernel,
  userland,
  stamp,
}:

runCommand "remarkable2-bundle"
  {
    nativeBuildInputs = [
      gnutar
      xz
    ];
  }
  ''
    root=$PWD/rm-lockdown
    mkdir -p $root/kernel/lib/modules

    cp -r ${userland}/opt $root/opt

    cp ${kernel}/zImage ${kernel}/config $root/kernel/
    if [ -d ${kernel}/dtbs ]; then cp -r ${kernel}/dtbs $root/kernel/dtbs; fi
    cp -r ${kernel.modules}/lib/modules/${kernel.modDirVersion} $root/kernel/lib/modules/
    # build/ and source/ point into the build sandbox.
    chmod -R u+w $root/kernel
    rm -f $root/kernel/lib/modules/${kernel.modDirVersion}/{build,source}
    cp ${./kernel-required.txt} $root/kernel/required-options

    cat > $root/VERSION <<EOF
    BUNDLE_STAMP=${stamp}
    BUNDLE_KERNEL_RELEASE=${kernel.modDirVersion}
    BUNDLE_KERNEL_SOURCE_REV=${kernel.sourceRev}
    EOF

    (cd $root && find . -type f ! -name MANIFEST.sha256 | LC_ALL=C sort | xargs sha256sum > MANIFEST.sha256)

    mkdir -p $out
    tar --sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner -cf - rm-lockdown \
      | xz -9 -T1 > $out/remarkable2-bundle.tar.xz
    (cd $out && sha256sum remarkable2-bundle.tar.xz > remarkable2-bundle.tar.xz.sha256)
  ''
