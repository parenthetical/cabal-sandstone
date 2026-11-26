{
  description = "cabal-sandstone: build a Cabal project as per-module Nix derivations";

  # Relative URLs resolve against this flake's directory. A flake that takes
  # this one as an input resolves them against its own directory when it has
  # to fetch them, so it has to override them with absolute URLs. cabal is a
  # shallow clone.
  inputs = {
    sandstone-source = {
      url = "git+file:./sandstone?ref=cabal-sandstone";
      flake = false;
    };
    cabal-source = {
      url = "git+file:./cabal?ref=cabal-build-backend&shallow=1";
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

      # The tool with another default compiler, package index or
      # pkg-config map, for example in a home-manager configuration:
      #
      #   cabal-sandstone.lib.x86_64-linux.cabalSandstoneWith {
      #     ghc = pkgs.haskell.compiler.ghc9141;
      #     packageIndex = pkgs.all-cabal-hashes;
      #     pkgConfigMap = cabal-sandstone.lib.x86_64-linux.pkgConfigMap {
      #       inherit pkgs;
      #       packages = [ pkgs.zlib pkgs.glib ];
      #       additions = { "glib-2.0" = pkgs.glib; };
      #     };
      #   }
      lib.${system} = {
        inherit (project) cabalSandstoneWith;
        pkgConfigMap = import ./nix/pkg-config-map.nix;
      };

      devShells.${system}.default = project.shell;
    };
}
