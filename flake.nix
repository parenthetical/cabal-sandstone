{
  description = "cabal-sandstone: build a Cabal project as per-module Nix derivations";

  # code.obsidian.systems serves the forks over SSH only. nix-build reads
  # the submodule checkouts instead, see default.nix.
  inputs = {
    sandstone-source = {
      url = "git+ssh://git@code.obsidian.systems/src/sandstone.git?ref=cabal-sandstone";
      flake = false;
    };
    cabal-source = {
      url = "git+ssh://git@code.obsidian.systems/src/cabal.git?ref=cabal-build-backend&shallow=1";
      flake = false;
    };
    # hnix-store's overlay reads test data from its submodule, the Nix
    # repository. default.nix fetches the commit that flake.lock pins.
    hnix-store-source = {
      url = "git+https://github.com/haskell-nix/hnix-store?ref=master&submodules=1&shallow=1";
      flake = false;
    };
  };

  outputs = { self, sandstone-source, cabal-source, hnix-store-source }:
    let
      # The derivations that the tool writes are for x86_64-linux.
      system = "x86_64-linux";
      project = import ./default.nix {
        inherit system;
        sandstoneSource = sandstone-source.outPath;
        cabalSource = cabal-source.outPath;
        hnixStoreSource = hnix-store-source.outPath;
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
      # map, library-name map or system dependencies, for example in a home-manager
      # configuration:
      #
      #   cabal-sandstone.lib.x86_64-linux.cabalSandstoneWith {
      #     ghc = pkgs.haskell.compiler.ghc9141;
      #     packageIndex = pkgs.all-cabal-hashes;
      #     pkgConfigMap = cabal-sandstone.lib.x86_64-linux.pkgConfigMap {
      #       inherit pkgs;
      #       packages = [ pkgs.zlib pkgs.glib ];
      #       additions = { "glib-2.0" = pkgs.glib; };
      #     };
      #     systemDependencies = [ (pkgs.lib.getDev pkgs.lmdb) (pkgs.lib.getLib pkgs.lmdb) ];
      #   }
      lib.${system} = {
        inherit (project) cabalSandstoneWith;
        pkgConfigMap = import ./nix/pkg-config-map.nix;
        libraryMap = import ./nix/library-map.nix;
      };

      nixosModules.default = import ./nix/nixos-module.nix {
        inherit (project) cabal-fork cabalSandstoneWith;
        pkgConfigMap = import ./nix/pkg-config-map.nix;
      };

      devShells.${system}.default = project.shell;
    };
}
