# rm-notes: rmfakecloud's notebooks -> markdown (rm_notes/pipeline.py).
#
# rmscene comes from nixpkgs. rmc is built from git at a pinned commit, never
# PyPI: rmc 0.3.0 on PyPI pins rmscene <0.7, two generations behind the v6
# parser this needs. The unit tests run in checkPhase, so the package does not
# build unless they pass.
{
  lib,
  python3Packages,
  fetchFromGitHub,
}:

let
  rmc = python3Packages.buildPythonPackage {
    pname = "rmc";
    version = "0.3.1-unstable-2026-11-22";
    pyproject = true;
    src = fetchFromGitHub {
      owner = "ricklupton";
      repo = "rmc";
      rev = "d140843eca0eed59a1211b26560a01cd530bcd65";
      hash = "sha256-BzTCFgQzUd13cm6wAMtuXjbiRw07k+mR9iG4EckixXc=";
    };
    build-system = [ python3Packages.poetry-core ];
    dependencies = with python3Packages; [
      rmscene
      click
    ];
    # Its pyproject pins rmscene to the 0.8 series, which nixpkgs carries.
    pythonImportsCheck = [ "rmc.exporters.svg" ];
  };
in
python3Packages.buildPythonApplication {
  pname = "rm-notes";
  version = "1";
  pyproject = true;
  src = lib.cleanSource ./.;

  build-system = [ python3Packages.setuptools ];
  dependencies = [
    python3Packages.rmscene
    rmc
  ];

  nativeCheckInputs = [ python3Packages.pytestCheckHook ];
  # tests/fixtures.py is imported by the tests as a plain module.
  preCheck = ''
    export PYTHONPATH=$PWD/tests:$PYTHONPATH
  '';

  passthru = { inherit rmc; };

  meta.mainProgram = "rm-notes";
}
