# What test/compatibility/build-sample.sh runs.
{ repository ? import ../.. {} }:

let
  inherit (repository) pkgs haskellPackages;
  libraries = import ./pkg-config-libraries.nix { inherit pkgs; };
in
rec {
  # It reads the package index with the cabal fork's cabal-install, like
  # the cabal that builds the sample.
  choose-sample = pkgs.haskell.lib.justStaticExecutables (haskellPackages.callCabal2nix "choose-sample" ./choose-sample {
    inherit (haskellPackages.cabalFork) Cabal Cabal-syntax cabal-install cabal-install-solver;
  });

  pkgConfigMap = import ../../nix/pkg-config-map.nix { inherit (libraries) pkgs packages additions; };

  tool = repository.cabalSandstoneWith { ghc = repository.testGhc; inherit pkgConfigMap; };

  # Plain cabal runs on the host, and finds the same libraries through
  # pkg-config, or for extra-libraries through the C compiler's flags.
  plainCabalShell = pkgs.mkShell {
    packages = [ pkgs.pkg-config ];
    buildInputs = libraries.libraries;
  };
}
