{
  description = "cabal-sandstone: build a Cabal project as per-module Nix derivations";

  # default.nix builds sandstone, hnix-store and cabal from the submodules.
  inputs.self.submodules = true;

  outputs = { self }:
    let
      # The derivations that the tool writes are for x86_64-linux.
      system = "x86_64-linux";
      project = import ./default.nix { inherit system; };
    in {
      packages.${system} = {
        default = project.cabal-sandstone;
        inherit (project) cabal-sandstone;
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
