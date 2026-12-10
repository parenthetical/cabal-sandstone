{
  description = "cabal-sandstone: build a Cabal project as per-module Nix derivations";

  # The forks' committed sources. nix-build reads the submodule checkouts
  # instead, with their uncommitted changes, see default.nix.
  inputs = {
    sandstone-source = {
      url = "git+https://github.com/obsidiansystems/sandstone?ref=cabal-sandstone-backend-wip";
      flake = false;
    };
    cabal-source = {
      url = "git+https://github.com/parenthetical/cabal?ref=cabal-graph-planning&shallow=1";
      flake = false;
    };
    # Our haskell.nix copy, which nix/pkg-config-map.nix and
    # nix/library-map.nix read.
    haskell-nix-source = {
      url = "git+https://github.com/parenthetical/haskell.nix?ref=cabal-sandstone&shallow=1";
      flake = false;
    };
    # Our hnix-store fork. Its overlay reads test data from its submodule,
    # the Nix repository.
    hnix-store-source = {
      url = "git+https://github.com/parenthetical/hnix-store?ref=cabal-sandstone-to-upstream&submodules=1&shallow=1";
      flake = false;
    };
    # Our Nix fork, the daemon that the tests run.
    nix-fork-source = {
      url = "git+https://github.com/parenthetical/nix?ref=cabal-sandstone&shallow=1";
      flake = false;
    };
  };

  outputs = { self, sandstone-source, cabal-source, haskell-nix-source, hnix-store-source, nix-fork-source }:
    let
      # The derivations that the tool writes are for x86_64-linux.
      system = "x86_64-linux";
      pkgConfigMap = arguments: import ./nix/pkg-config-map.nix ({ haskellNix = haskell-nix-source.outPath; } // arguments);
      libraryMap = arguments: import ./nix/library-map.nix ({ haskellNix = haskell-nix-source.outPath; } // arguments);
      project = import ./default.nix {
        inherit system;
        sandstoneSource = sandstone-source.outPath;
        cabalSource = cabal-source.outPath;
        haskellNixSource = haskell-nix-source.outPath;
        hnixStoreSource = hnix-store-source.outPath;
        nixForkSource = nix-fork-source.outPath;
      };
    in {
      packages.${system} = {
        default = project.cabal-sandstone;
        inherit (project) cabal-sandstone cabal-fork;
        # The Nix that the tool needs as the daemon: 2.36, which has the
        # builder-rpc-v0 system feature.
        inherit (project) nix;
      };

      # The tool with another default compiler, package index, pkg-config
      # map, library-name map or system dependencies, for example in a
      # home-manager configuration:
      #
      #   cabal-sandstone.lib.x86_64-linux.cabalSandstoneWith {
      #     ghc = pkgs.haskell.compiler.ghc9141;
      #     packageIndex = pkgs.all-cabal-hashes;
      #     pkgConfigMap = cabal-sandstone.lib.x86_64-linux.pkgConfigMap {
      #       inherit pkgs;
      #       additions = { quantlib = pkgs.quantlib; };
      #     };
      #     libraryMap = cabal-sandstone.lib.x86_64-linux.libraryMap {
      #       inherit pkgs;
      #       additions = { pcre = pkgs.pcre; };
      #     };
      #     systemDependencies = [ (pkgs.lib.getDev pkgs.lmdb) (pkgs.lib.getLib pkgs.lmdb) ];
      #   }
      lib.${system} = {
        inherit (project) cabalSandstoneWith;
        inherit pkgConfigMap libraryMap;
      };

      nixosModules.default = import ./nix/nixos-module.nix {
        inherit (project) cabal-fork cabalSandstoneWith;
        inherit pkgConfigMap libraryMap;
      };

      devShells.${system} = {
        default = project.shell;
        plain = project.plainShell;
      };
    };
}
