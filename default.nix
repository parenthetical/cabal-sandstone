{
  # The forks' sources: the submodule checkouts, with their uncommitted
  # changes, or the flake's inputs.
  sandstoneSource ? ./sandstone,
  cabalSource ? ./cabal,
  haskellNixSource ? ./haskell.nix,
  # hnix-store's overlay reads test data from its own submodule, the Nix
  # repository, which a checkout only has with --recursive.
  hnixStoreSource ?
    if builtins.pathExists ./hnix-store/upstream-nix/src
    then ./hnix-store
    else throw "hnix-store/upstream-nix is empty: run git submodule update --init --recursive",
  nixForkSource ?
    if builtins.pathExists ./nix-fork/src
    then ./nix-fork
    else throw "nix-fork is empty: run git submodule update --init nix-fork",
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
  cabalForkPackages = self:
    let
      # Each package gets the fork's packages that it takes as arguments.
      forkPackage = name:
        let
          expression = import "${self.haskellSrc2nix { inherit name; src = cabalSource + "/${name}"; }}/default.nix";
        in
          with pkgs.haskell.lib;
          disableLibraryProfiling (doJailbreak (dontHaddock (dontCheck
            (self.callPackage expression
              (builtins.intersectAttrs (builtins.functionArgs expression) (forkPackages // testOnly))))));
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
        Cabal-syntax-backpack = forkPackage "Cabal-syntax-backpack";
        Cabal = forkPackage "Cabal";
        Cabal-hooks = forkPackage "Cabal-hooks";
        hooks-exe = forkPackage "hooks-exe";
        # Its bounds exclude the fork's Cabal-syntax, and it would be
        # configured against the compiler's own.
        hackage-security = with pkgs.haskell.lib; disableLibraryProfiling (dontHaddock (dontCheck
          (overrideCabal
            (self.hackage-security.override { inherit (forkPackages) Cabal Cabal-syntax; })
            (old: {
              postPatch = (old.postPatch or "") + ''
                sed -i -E 's/(Cabal(-syntax)?[^,]*)<[ ]*3\.[0-9]+/\1< 4/' hackage-security.cabal
              '';
            }))));
        cabal-install-solver = forkPackage "cabal-install-solver";
        cabal-install = forkPackage "cabal-install";
      };
    in forkPackages;

  # GHC 9.14, the compiler that the projects the tool builds need.
  haskellPackages = pkgs.haskell.packages.ghc914.override {
    overrides = lib.composeExtensions
      (import (hnixStoreSource + "/overlay.nix") pkgs null)
      (self: super: {
        # A flake input already holds only the committed files, so there's
        # nothing to filter.
        # It and the tool depend on hnix-store, whose profiling build is
        # off.
        # The sandstone repository has the package in a directory of its own.
        sandstone = pkgs.haskell.lib.disableLibraryProfiling (self.callCabal2nix "sandstone"
          (if builtins.isPath sandstoneSource
            then haskellSource (sandstoneSource + "/sandstone") [
              (sandstoneSource + "/sandstone/CHANGELOG.md")
              (sandstoneSource + "/sandstone/LICENSE")
              (sandstoneSource + "/sandstone/sandstone.cabal")
              (sandstoneSource + "/sandstone/src")
              (sandstoneSource + "/sandstone/src-bin")
            ]
            else sandstoneSource + "/sandstone")
          {});

        cabal-sandstone-unwrapped = pkgs.haskell.lib.disableLibraryProfiling (pkgs.haskell.lib.dontHaddock (self.callCabal2nix "cabal-sandstone"
          (haskellSource ./cabal-sandstone [
            ./cabal-sandstone/cabal-sandstone.cabal
            ./cabal-sandstone/app
            ./cabal-sandstone/src
          ])
          { inherit (self.cabalFork) Cabal Cabal-syntax cabal-install cabal-install-solver hackage-security hooks-exe; }));

        hnix-store-json = pkgs.haskell.lib.disableLibraryProfiling (pkgs.haskell.lib.dontCheck super.hnix-store-json);
        # With GHC 9.14, the profiling build can't link the splices that
        # dependent-sum-template's deriveGEq runs.
        hnix-store-aterm = pkgs.haskell.lib.disableLibraryProfiling super.hnix-store-aterm;
        hnix-store-core = pkgs.haskell.lib.disableLibraryProfiling super.hnix-store-core;
        hnix-store-nar = pkgs.haskell.lib.disableLibraryProfiling super.hnix-store-nar;
        hnix-store-remote = pkgs.haskell.lib.disableLibraryProfiling super.hnix-store-remote;
        hnix-store-tests = pkgs.haskell.lib.disableLibraryProfiling super.hnix-store-tests;

        # Their bounds exclude GHC 9.14's base, containers or
        # template-haskell.
        constraints-extras = pkgs.haskell.lib.doJailbreak super.constraints-extras;
        dependent-map = pkgs.haskell.lib.doJailbreak super.dependent-map;
        dependent-monoidal-map = pkgs.haskell.lib.doJailbreak super.dependent-monoidal-map;
        dependent-sum-aeson-orphans = pkgs.haskell.lib.doJailbreak super.dependent-sum-aeson-orphans;
        dependent-sum-template = pkgs.haskell.lib.doJailbreak super.dependent-sum-template;
        tasty-hspec = pkgs.haskell.lib.doJailbreak super.tasty-hspec;
        # Its tests need a local web server.
        HTTP = pkgs.haskell.lib.dontCheck super.HTTP;
        # The release doesn't compile with containers 0.8, which GHC 9.14
        # ships. alga's master has the fix.
        algebraic-graphs = pkgs.haskell.lib.appendPatch (pkgs.haskell.lib.doJailbreak super.algebraic-graphs)
          (pkgs.fetchpatch {
            url = "https://github.com/snowleopard/alga/commit/86534a23a31c223845ad4ee1d627c2ad38c52e93.patch";
            excludes = [ "algebraic-graphs.cabal" ];
            hash = "sha256-24vDj2zyrKWmRnfTlm+ldYyVSj6fhvO36RowtYeoptY=";
          });

        cabalFork = cabalForkPackages self;
      });
  };

  inherit (haskellPackages) sandstone;

  # Every builder derivation takes the tool's closure, so keep GHC and the
  # Haskell libraries out of it.
  cabal-sandstone-unwrapped = pkgs.haskell.lib.justStaticExecutables haskellPackages.cabal-sandstone-unwrapped;

  # The kinds of derivation that the tool writes, each with an executable
  # cabal-sandstone-KIND (CabalSandstone.Derivations.BuilderKind).
  builderKinds = [
    "compiler-description" "package-index" "unpack-source" "project-plan" "project"
    "package-skeleton" "configure-unit" "planned-registration" "package-database" "unit-plan"
    "extra-sources-plan" "repl-call" "install-unit" "pkg-config-module"
  ];

  # Content-addressed, so a change to code that an executable doesn't link
  # keeps its path, and the derivations that run it don't run again.
  builderExecutables = lib.genAttrs builderKinds (kind: pkgs.runCommand "cabal-sandstone-${kind}" {
    __contentAddressed = true;
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
  } ''
    mkdir -p $out/bin
    cp ${cabal-sandstone-unwrapped}/bin/cabal-sandstone-${kind} $out/bin/
  '');

  # Without the builder executables, which the wrapper's closure already
  # holds in their own copies.
  cabal-sandstone-command = pkgs.runCommand "cabal-sandstone-command" {} ''
    mkdir -p $out/bin
    cp ${cabal-sandstone-unwrapped}/bin/cabal-sandstone $out/bin/
  '';

  # The fork's cabal executable, which runs CABAL_BUILD_BACKEND to build
  # the plan's units.
  cabal-fork = pkgs.haskell.lib.justStaticExecutables haskellPackages.cabalFork.cabal-install;

  # ghc, packageIndex, pkgConfigMap, libraryMap and systemDependencies
  # become the wrapper's defaults as deriving paths, so building the wrapper doesn't
  # build them but keeps their .drv files alive. Only the build backend
  # reads the system dependencies' default; the cabal-sandstone command
  # takes them from --system-dependency.
  cabalSandstoneWith = { ghc ? null, packageIndex ? null, pkgConfigMap ? null, libraryMap ? null, systemDependencies ? [] }:
    let
      derivingPath = derivation:
        "${builtins.unsafeDiscardOutputDependency derivation.drvPath}^${derivation.outputName or "out"}";
      setDefault = variable: derivation:
        lib.optionalString (derivation != null)
          "--set-default ${variable} ${lib.escapeShellArg (derivingPath derivation)}";
      configureScriptTools = pkgs.buildEnv {
        name = "configure-script-tools";
        paths = with pkgs; [ bash coreutils gnused gnugrep gawk diffutils findutils ];
      };
    in
      pkgs.runCommand "cabal-sandstone"
        { nativeBuildInputs = [ pkgs.makeWrapper ]; }
        ''
          wrapperArguments=(
            --set-default CABAL_SANDSTONE_BASH ${pkgs.bash}
            --set-default CABAL_SANDSTONE_COREUTILS ${pkgs.coreutils}
            --set-default CABAL_SANDSTONE_CONFIGURE_SCRIPT_TOOLS ${configureScriptTools}
            --set-default CABAL_SANDSTONE_GIT ${pkgs.gitMinimal}
            --set-default CABAL_SANDSTONE_CACERT ${pkgs.cacert}
            ${lib.concatMapStringsSep "\n" (kind:
              "--set-default CABAL_SANDSTONE_${lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] kind)}_BUILDER ${builderExecutables.${kind}}")
              builderKinds}
            ${setDefault "CABAL_SANDSTONE_GHC" ghc}
            ${setDefault "CABAL_SANDSTONE_PACKAGE_INDEX" packageIndex}
            ${setDefault "CABAL_SANDSTONE_PKG_CONFIG_MAP" pkgConfigMap}
            ${setDefault "CABAL_SANDSTONE_LIBRARY_MAP" libraryMap}
            ${lib.optionalString (systemDependencies != [])
              "--set-default CABAL_SANDSTONE_SYSTEM_DEPENDENCIES ${lib.escapeShellArg (lib.concatMapStringsSep " " derivingPath systemDependencies)}"}
          )
          makeWrapper ${cabal-sandstone-command}/bin/cabal-sandstone $out/bin/cabal-sandstone "''${wrapperArguments[@]}"
          # The program for the cabal fork's CABAL_BUILD_BACKEND.
          makeWrapper ${cabal-sandstone-command}/bin/cabal-sandstone $out/bin/cabal-sandstone-build-backend \
            "''${wrapperArguments[@]}" --add-flags build-backend
        '';

  cabal-sandstone = cabalSandstoneWith {
    ghc = testGhc;
    packageIndex = testPackageIndex;
    pkgConfigMap = testPkgConfigMap;
    libraryMap = testLibraryMap;
  };

  # The fork's cabal with this tree's backend, to try a change to the
  # backend on a project. It overrides a CABAL_BUILD_BACKEND from the
  # environment, such as the installed backend's.
  cabal-with-tree-backend = pkgs.runCommand "cabal-with-tree-backend"
    { nativeBuildInputs = [ pkgs.makeWrapper ]; }
    ''
      makeWrapper ${cabal-fork}/bin/cabal $out/bin/cabal \
        --set CABAL_BUILD_BACKEND ${cabal-sandstone}/bin/cabal-sandstone-build-backend
    '';

  # A shell without a GHC, whose cabal builds with this tree's backend.
  shell = pkgs.mkShell {
    packages = [ cabal-with-tree-backend ];
  };

  # A shell with the tool's dependencies, for plain cabal. Its cabal keeps
  # a store per GHC store path, since the entries link against a GHC that
  # nothing keeps alive and cabal's store key only depends on the ABI.
  plainShell = haskellPackages.shellFor {
    packages = p: [ p.cabal-sandstone-unwrapped ];
    shellHook = ''
      plainCabalGhc=$(readlink -f "$(command -v ghc)")
      plainCabalStore=''${XDG_CACHE_HOME:-$HOME/.cache}/cabal-sandstone/plain-store/$(basename "$(dirname "$(dirname "$plainCabalGhc")")")
      mkdir -p "$TMPDIR/plain-cabal/bin"
      cat > "$TMPDIR/plain-cabal/bin/cabal" <<EOF
      #!${pkgs.runtimeShell}
      export CABAL_BUILD_BACKEND=
      exec ${haskellPackages.cabalFork.cabal-install}/bin/cabal --store-dir="$plainCabalStore" "\$@"
      EOF
      chmod +x "$TMPDIR/plain-cabal/bin/cabal"
      export PATH=$TMPDIR/plain-cabal/bin:$PATH
    '';
  };

  # The fork's Nix, built from the submodule. packages.<system>.nix is
  # nix-everything, which has bin/nix and the daemon.
  nix = (import nixForkSource).packages.${system}.nix;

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

  # haskell.nix's pkg-config map, for the tests and as the wrapper's
  # default. The tests that change the map extend these arguments.
  testPkgConfigMapArguments = {
    inherit pkgs;
    haskellNix = haskellNixSource;
  };
  testPkgConfigMap = import ./nix/pkg-config-map.nix testPkgConfigMapArguments;

  # haskell.nix's extra-libraries map, for the tests and as the wrapper's
  # default.
  testLibraryMap = import ./nix/library-map.nix {
    inherit pkgs;
    haskellNix = haskellNixSource;
  };

  # The compiler that the tests pass to cabal-sandstone as a deriving path,
  # and the default of the cabal-sandstone package.
  testGhc = pkgs.haskell.compiler.ghc9141;

  # A compiler environment whose extra package database only its wrappers
  # name, exposed through target-prefixed executable names. The package is
  # deliberately native: this tests executable discovery and preservation
  # of compiler wrappers, not WebAssembly code generation.
  testPrefixedGhc =
    let compiler = pkgs.haskell.packages.ghc914.ghcWithPackages (packages: [packages.split]);
    in pkgs.runCommand "prefixed-test-ghc" {} ''
      mkdir -p $out/bin
      for tool in ghc ghc-pkg hsc2hs haddock hpc runghc; do
        if [ -e ${compiler}/bin/$tool ]; then
          ln -s ${compiler}/bin/$tool $out/bin/test-target-$tool
        fi
      done
    '';
}
