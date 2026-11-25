{
  description = "cabal-sandstone: build a Cabal project as per-module Nix derivations";

  # Relative URLs resolve against this flake's directory, also when another
  # flake takes this one as an input. cabal is a shallow clone, and
  # hnix-store's overlay needs its Nix submodule from GitHub.
  inputs = {
    sandstone-source = {
      url = "git+file:./sandstone?ref=cabal-sandstone";
      flake = false;
    };
    cabal-source = {
      url = "git+file:./cabal?ref=cabal-module-builder&shallow=1";
      flake = false;
    };
    hnix-store-source = {
      url = "git+file:./hnix-store?ref=store-path-text-order&submodules=1&shallow=1";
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

      # The tool with another default compiler or package index, for
      # example in a home-manager configuration:
      #
      #   cabal-sandstone.lib.x86_64-linux.cabalSandstoneWith {
      #     ghc = pkgs.haskell.compiler.ghc9141;
      #     packageIndex = pkgs.all-cabal-hashes;
      #   }
      lib.${system} = {
        inherit (project) cabalSandstoneWith;
      };

      devShells.${system}.default = project.shell;
    };
}
