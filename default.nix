{
  pkgsFunc ? import ./sandstone/dep/nixpkgs,
  system ? builtins.currentSystem,
}:

rec {
  pkgs = pkgsFunc { localSystem = { inherit system; }; };

  inherit (pkgs) lib;

  haskellSource = root: subdirectories:
    lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions subdirectories;
    };

  # The packages of the cabal fork. They are not the package set's Cabal,
  # because every package with a custom Setup.hs would then compile it
  # against the fork. Their tests need the repository's test suite
  # packages, which are not built here.
  cabalForkPackages = self:
    let
      forkPackage = name: arguments:
        with pkgs.haskell.lib;
        doJailbreak (dontHaddock (dontCheck (self.callCabal2nix name (./cabal + "/${name}") arguments)));
      testOnly = {
        Cabal-described = null;
        Cabal-QuickCheck = null;
        Cabal-tree-diff = null;
        Cabal-tests = null;
      };
    in rec {
      Cabal-syntax = forkPackage "Cabal-syntax" {};
      Cabal = forkPackage "Cabal" { inherit Cabal-syntax; };
      Cabal-hooks = forkPackage "Cabal-hooks" { inherit Cabal Cabal-syntax; };
      hooks-exe = forkPackage "hooks-exe" { inherit Cabal Cabal-syntax Cabal-hooks; };
      hackage-security = pkgs.haskell.lib.dontCheck
        (self.hackage-security.override { inherit Cabal Cabal-syntax; });
      cabal-install-solver = forkPackage "cabal-install-solver"
        { inherit Cabal Cabal-syntax; };
      cabal-install = forkPackage "cabal-install"
        ({ inherit Cabal Cabal-syntax cabal-install-solver hooks-exe hackage-security; } // testOnly);
    };

  haskellPackages = pkgs.haskellPackages.override {
    overrides = lib.composeExtensions
      (import ./hnix-store/overlay.nix pkgs null)
      (self: super: {
        sandstone = self.callCabal2nix "sandstone"
          (haskellSource ./sandstone [
            ./sandstone/CHANGELOG.md
            ./sandstone/LICENSE
            ./sandstone/sandstone.cabal
            ./sandstone/src
            ./sandstone/src-bin
          ])
          {};

        cabal-sandstone-unwrapped = pkgs.haskell.lib.dontHaddock (self.callCabal2nix "cabal-sandstone"
          (haskellSource ./cabal-sandstone [
            ./cabal-sandstone/cabal-sandstone.cabal
            ./cabal-sandstone/app
            ./cabal-sandstone/src
          ])
          {});

        hnix-store-json = pkgs.haskell.lib.dontCheck super.hnix-store-json;

        cabalFork = cabalForkPackages self;
      });
  };

  inherit (haskellPackages) sandstone cabal-sandstone-unwrapped;

  # The derivations that cabal-sandstone writes run these in their shell
  # scripts, so it is told where they are.
  cabal-sandstone = pkgs.runCommand "cabal-sandstone"
    { nativeBuildInputs = [ pkgs.makeWrapper ]; }
    ''
      makeWrapper ${cabal-sandstone-unwrapped}/bin/cabal-sandstone $out/bin/cabal-sandstone \
        --set-default CABAL_SANDSTONE_BASH ${pkgs.bash} \
        --set-default CABAL_SANDSTONE_COREUTILS ${pkgs.coreutils} \
        --set-default CABAL_SANDSTONE_LNDIR ${pkgs.lndir}
    '';

  nix = (builtins.getFlake "github:NixOS/nix/88907193c54fcd5184cf59d14b693188e2875168").packages.${system}.nix;

  # The compiler that the tests pass to cabal-sandstone as a deriving path.
  testGhc = pkgs.ghc;
}
