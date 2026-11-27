# What test/compatibility/build-sample.sh runs.
#
# pkgConfigModulesFile: the pkg-config modules that Hackage packages
#   name, one per line, as choose-sample writes them. plainCabalShell
#   gets the packages that haskell.nix's map has for them.
{ repository ? import ../.. {}, pkgConfigModulesFile ? null }:

let
  inherit (repository) pkgs haskellPackages;
  inherit (pkgs) lib;
in
rec {
  # It reads the package index with the cabal fork's cabal-install, like
  # the cabal that builds the sample.
  choose-sample = pkgs.haskell.lib.justStaticExecutables (haskellPackages.callCabal2nix "choose-sample" ./choose-sample {
    inherit (haskellPackages.cabalFork) Cabal Cabal-syntax cabal-install cabal-install-solver;
  });

  pkgConfigMap = repository.testPkgConfigMap;

  tool = repository.cabalSandstoneWith {
    ghc = repository.testGhc;
    inherit pkgConfigMap;
    libraryMap = repository.testLibraryMap;
  };

  # Plain cabal runs on the host, and finds the same libraries through
  # the map's pkg-config, or for extra-libraries through the C compiler's
  # flags. pkgs.pkgconf's setup hook passes the buildInputs' pkg-config
  # directories to the pkgconf wrapper that the map's pkg-config runs.
  plainCabalShell =
    assert lib.assertMsg (pkgConfigModulesFile != null) "plainCabalShell needs pkgConfigModulesFile";
    pkgs.mkShell {
      packages = [ pkgs.pkgconf pkgConfigMap.pkgConfig ];
      buildInputs = pkgConfigMap.packagesOf
        (lib.filter (name: name != "") (lib.splitString "\n" (builtins.readFile pkgConfigModulesFile)));
    };
}
