{
  # The forks' sources: the submodule checkouts, with their uncommitted
  # changes, or the flake's inputs.
  sandstoneSource ? ./sandstone,
  cabalSource ? ./cabal,
  # The cabal fork in which cabal runs CABAL_HASKELL_MODULE_BUILDER
  # (option 1 in PLAN.org).
  cabalOption1Source ? ./cabal-option-1,
  # The cabal fork in which cabal runs CABAL_BUILD_BACKEND to build the
  # plan's units (option 2 in PLAN.org).
  cabalOption2Source ? ./cabal-option-2,
  hnixStoreSource ? ./hnix-store,
  pkgsFunc ? import (sandstoneSource + "/dep/nixpkgs"),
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
  cabalForkPackages = cabalSource: self:
    let
      # Each package gets the fork's packages that it takes as arguments.
      forkPackage = name:
        let
          expression = import "${self.haskellSrc2nix { inherit name; src = cabalSource + "/${name}"; }}/default.nix";
        in
          with pkgs.haskell.lib;
          doJailbreak (dontHaddock (dontCheck
            (self.callPackage expression
              (builtins.intersectAttrs (builtins.functionArgs expression) (forkPackages // testOnly)))));
      testOnly = {
        Cabal-described = null;
        Cabal-QuickCheck = null;
        Cabal-tree-diff = null;
        Cabal-tests = null;
      };
      forkPackages = {
        # The compiler comes with an older version.
        semaphore-compat = pkgs.haskell.lib.dontCheck (self.callHackageDirect { pkg = "semaphore-compat"; ver = "2.0.1"; sha256 = "0zm0gbj5g1mnnf2090ryq1rpkf84hhjm32xhvf865bnfnya6bgfp"; } {});
        Cabal-syntax = forkPackage "Cabal-syntax";
        Cabal = forkPackage "Cabal";
        Cabal-hooks = forkPackage "Cabal-hooks";
        hooks-exe = forkPackage "hooks-exe";
        # Its bounds exclude the fork's Cabal-syntax, and it would be
        # configured against the compiler's own.
        hackage-security = with pkgs.haskell.lib; dontCheck
          (overrideCabal
            (self.hackage-security.override { inherit (forkPackages) Cabal Cabal-syntax; })
            (old: {
              postPatch = (old.postPatch or "") + ''
                sed -i -E 's/(Cabal(-syntax)?[^,]*)<[ ]*3\.[0-9]+/\1< 4/' hackage-security.cabal
              '';
            }));
        cabal-install-solver = forkPackage "cabal-install-solver";
        cabal-install = forkPackage "cabal-install";
      };
    in forkPackages;

  # The tool and the cabal executable built against one cabal fork.
  withCabalFork = cabalSource: rec {
    haskellPackages = pkgs.haskellPackages.override {
      overrides = lib.composeExtensions
        (import (hnixStoreSource + "/overlay.nix") pkgs null)
        (self: super: {
          # A flake input already holds only the committed files, so there's
          # nothing to filter.
          sandstone = self.callCabal2nix "sandstone"
            (if builtins.isPath sandstoneSource
              then haskellSource sandstoneSource [
                (sandstoneSource + "/CHANGELOG.md")
                (sandstoneSource + "/LICENSE")
                (sandstoneSource + "/sandstone.cabal")
                (sandstoneSource + "/src")
                (sandstoneSource + "/src-bin")
              ]
              else sandstoneSource)
            {};

          cabal-sandstone-unwrapped = pkgs.haskell.lib.dontHaddock (self.callCabal2nix "cabal-sandstone"
            (haskellSource ./cabal-sandstone [
              ./cabal-sandstone/cabal-sandstone.cabal
              ./cabal-sandstone/app
              ./cabal-sandstone/src
            ])
            { inherit (self.cabalFork) Cabal Cabal-syntax cabal-install cabal-install-solver hackage-security; });

          hnix-store-json = pkgs.haskell.lib.dontCheck super.hnix-store-json;

          cabalFork = cabalForkPackages cabalSource self;
        });
    };

    inherit (haskellPackages) sandstone cabal-sandstone-unwrapped;

    # The fork's cabal executable, which runs CABAL_HASKELL_MODULE_BUILDER
    # to compile the Haskell modules of the units it builds.
    cabal-fork = pkgs.haskell.lib.justStaticExecutables haskellPackages.cabalFork.cabal-install;

    # ghc, packageIndex and pkgConfigMap become the wrapper's defaults as
    # deriving paths, so building the wrapper doesn't build them but keeps
    # their .drv files alive.
    cabalSandstoneWith = { ghc ? null, packageIndex ? null, pkgConfigMap ? null }:
      let
        derivingPath = derivation:
          "${builtins.unsafeDiscardOutputDependency derivation.drvPath}^${derivation.outputName or "out"}";
        setDefault = variable: derivation:
          lib.optionalString (derivation != null)
            "--set-default ${variable} ${lib.escapeShellArg (derivingPath derivation)}";
      in
        pkgs.runCommand "cabal-sandstone"
          { nativeBuildInputs = [ pkgs.makeWrapper ]; }
          ''
            wrapperArguments=(
              --set-default CABAL_SANDSTONE_BASH ${pkgs.bash}
              --set-default CABAL_SANDSTONE_COREUTILS ${pkgs.coreutils}
              --set-default CABAL_SANDSTONE_LNDIR ${pkgs.lndir}
              --set-default CABAL_SANDSTONE_GIT ${pkgs.gitMinimal}
              --set-default CABAL_SANDSTONE_CACERT ${pkgs.cacert}
              ${setDefault "CABAL_SANDSTONE_GHC" ghc}
              ${setDefault "CABAL_SANDSTONE_PACKAGE_INDEX" packageIndex}
              ${setDefault "CABAL_SANDSTONE_PKG_CONFIG_MAP" pkgConfigMap}
            )
            makeWrapper ${cabal-sandstone-unwrapped}/bin/cabal-sandstone $out/bin/cabal-sandstone "''${wrapperArguments[@]}"
            # The program for the cabal fork's CABAL_HASKELL_MODULE_BUILDER.
            makeWrapper ${cabal-sandstone-unwrapped}/bin/cabal-sandstone $out/bin/cabal-sandstone-module-builder \
              "''${wrapperArguments[@]}" --add-flags compile-haskell-modules
            # The program for the cabal fork's CABAL_BUILD_BACKEND.
            makeWrapper ${cabal-sandstone-unwrapped}/bin/cabal-sandstone $out/bin/cabal-sandstone-build-backend \
              "''${wrapperArguments[@]}" --add-flags build-backend
          '';

    cabal-sandstone = cabalSandstoneWith { ghc = testGhc; packageIndex = testPackageIndex; pkgConfigMap = testPkgConfigMap; };

    # A shell with the tool's dependencies, for compiling it with cabal.
    shell = haskellPackages.shellFor {
      packages = p: [ p.cabal-sandstone-unwrapped ];
    };
  };

  inherit (withCabalFork cabalSource)
    haskellPackages sandstone cabal-sandstone-unwrapped cabal-fork cabalSandstoneWith cabal-sandstone shell;

  cabal-sandstone-option-1 = (withCabalFork cabalOption1Source).cabal-sandstone;
  cabal-fork-option-1 = (withCabalFork cabalOption1Source).cabal-fork;

  cabal-sandstone-option-2 = (withCabalFork cabalOption2Source).cabal-sandstone;
  cabal-fork-option-2 = (withCabalFork cabalOption2Source).cabal-fork;

  nix = (builtins.getFlake "github:NixOS/nix/88907193c54fcd5184cf59d14b693188e2875168").packages.${system}.nix;

  # The package index that the tests pass to cabal-sandstone, and the
  # default of the cabal-sandstone package. The pinned
  # nixpkgs has a Hackage snapshot from 2026-04-24, which lacks the
  # revisions that allow GHC 9.14's base and template-haskell. This is
  # the snapshot of nixpkgs' haskell-updates branch.
  testPackageIndex = pkgs.fetchurl {
    name = "all-cabal-hashes-ddc1c74.tar.gz";
    url = "https://github.com/commercialhaskell/all-cabal-hashes/archive/ddc1c746eaf28cac8e70f05000498ab101da822e.tar.gz";
    sha256 = "17cgbbxq95566z4bkqkm1k0rf93f4k14k2apdj1xzlp2nkghkb4k";
  };

  # The pkg-config modules of the test fixtures. glib's metadata doesn't
  # list glib-2.0, which gobject-2.0 requires. The tests that change the
  # map extend these arguments.
  testPkgConfigMapArguments = {
    inherit pkgs;
    packages = with pkgs; [ zlib glib libffi pcre2 libsysprof-capture ];
    additions = { "glib-2.0" = pkgs.glib; };
  };
  testPkgConfigMap = import ./nix/pkg-config-map.nix testPkgConfigMapArguments;

  # The compiler that the tests pass to cabal-sandstone as a deriving path,
  # and the default of the cabal-sandstone package.
  testGhc = pkgs.haskell.compiler.ghc9141;
}
