# What test/compatibility/build-sample.sh runs.
{ repository ? import ../.. {} }:

let
  inherit (repository) pkgs haskellPackages;
in
rec {
  # It reads the package index with the cabal fork's cabal-install, like
  # the cabal that builds the sample.
  choose-sample = pkgs.haskell.lib.justStaticExecutables (haskellPackages.callCabal2nix "choose-sample" ./choose-sample {
    inherit (haskellPackages.cabalFork) Cabal Cabal-syntax cabal-install cabal-install-solver;
  });
}
