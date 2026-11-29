# rmfakecloud's on-device TLS proxy (a fork of yi-jiayu/secure): listens on
# 127.0.0.1:443 for the reMarkable cloud names and forwards to one upstream.
# Pure Go, so CGO off gives a static binary for the tablet.
{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:

buildGoModule rec {
  pname = "rmfakecloud-proxy";
  version = "0-unstable-2026-09-23";

  src = fetchFromGitHub {
    owner = "ddvk";
    repo = "rmfakecloud-proxy";
    rev = "2b63b934e823fb5c7e02aa88be538a7949f3f5fd";
    hash = "sha256-uxxsQxOcy0b2p7bzVE9yO3l/Ax4XRRKHoLeXW/u1NcA=";
  };

  vendorHash = "sha256-iu2QE+vvenFWpOOz1NHVQHudiWkvkKqZvD4ZX4Xa1sY=";

  env.CGO_ENABLED = "0";
  ldflags = [
    "-s"
    "-w"
  ];

  # generate/ is a second `package main` (the go:generate helper).
  subPackages = [ "." ];

  # version.go is go-generated from `git describe`, and the source has no .git.
  preBuild = ''
    cat > version.go <<EOF
    package main

    const Version = "rmfakecloud-proxy ${version} (${src.rev})"
    EOF
  '';

  # The module is github.com/yi-jiayu/secure, so the binary is named `secure`.
  postInstall = ''
    mv $out/bin/secure $out/bin/rmfakecloud-proxy
  '';

  meta = {
    description = "TLS reverse proxy that points a reMarkable tablet at rmfakecloud";
    homepage = "https://github.com/ddvk/rmfakecloud-proxy";
    license = lib.licenses.mit;
    mainProgram = "rmfakecloud-proxy";
  };
}
