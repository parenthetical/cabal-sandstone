# The README's example of a dynamic derivation that runs
# `cabal-sandstone --dry-run`, for test/dry-run-derivation.sh.
{ repository, project }:

let
  inherit (import repository { })
    pkgs cabal-sandstone testGhc testPackageIndex testPkgConfigMap testLibraryMap;

  # A derivation's output as cabal-sandstone takes it, DRV^OUTPUT, so that
  # Nix builds it when it builds the project instead of before.
  derivingPath = output:
    "${builtins.unsafeDiscardOutputDependency output.drvPath}^${output.outputName or "out"}";
in
# Not stdenv.mkDerivation: its setup needs $out, and this derivation has
# none, because its output comes through the builder RPC instead.
derivation {
  # The output is the derivation that cabal-sandstone writes, project.drv,
  # so it has that derivation's file name.
  name = "project.drv.drv";
  inherit (pkgs.stdenv.hostPlatform) system;
  builder = pkgs.writeShellScript "plan-project" ''
    exec ${cabal-sandstone}/bin/cabal-sandstone --dry-run \
      --ghc ${derivingPath testGhc} \
      --package-index ${derivingPath testPackageIndex} \
      --pkg-config-map ${derivingPath testPkgConfigMap} \
      --library-map ${derivingPath testLibraryMap} \
      ${project}
  '';
  # cabal-sandstone adds derivations to the store and makes one of them
  # this derivation's output, which the Nix fork's builder RPC lets it do.
  requiredSystemFeatures = [ "builder-rpc-v0" ];
  __contentAddressed = true;
  outputHashMode = "text";
  outputHashAlgo = "sha256";
}
