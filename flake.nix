{
  description = "cabal-sandstone: build a Cabal project as per-module Nix derivations";

  # Relative URLs resolve against this flake's directory. A flake that takes
  # this one as an input resolves them against its own directory when it has
  # to fetch them, so it has to override them with absolute URLs. cabal is a
  # shallow clone, and hnix-store's overlay needs its Nix submodule from
  # GitHub.
  inputs = {
    sandstone-source = {
      url = "git+file:./sandstone?ref=cabal-sandstone";
      flake = false;
    };
    cabal-source = {
      url = "git+file:./cabal?ref=cabal-sandstone&shallow=1";
      flake = false;
    };
    # The fork in which cabal runs CABAL_HASKELL_MODULE_BUILDER (option 1
    # in PLAN.org), a second checkout of the cabal fork.
    cabal-option-1-source = {
      url = "git+file:./cabal-option-1?ref=cabal-module-builder&shallow=1";
      flake = false;
    };
    # The fork in which cabal runs CABAL_BUILD_BACKEND (option 2 in
    # PLAN.org), a third checkout of the cabal fork.
    cabal-option-2-source = {
      url = "git+file:./cabal-option-2?ref=cabal-build-backend&shallow=1";
      flake = false;
    };
    hnix-store-source = {
      url = "git+file:./hnix-store?ref=store-path-text-order&submodules=1&shallow=1";
      flake = false;
    };
  };

  outputs = { self, sandstone-source, cabal-source, cabal-option-1-source, cabal-option-2-source, hnix-store-source }:
    let
      # The derivations that the tool writes are for x86_64-linux.
      system = "x86_64-linux";
      project = import ./default.nix {
        inherit system;
        sandstoneSource = sandstone-source.outPath;
        cabalSource = cabal-source.outPath;
        cabalOption1Source = cabal-option-1-source.outPath;
        cabalOption2Source = cabal-option-2-source.outPath;
        hnixStoreSource = hnix-store-source.outPath;
      };
    in {
      packages.${system} = {
        default = project.cabal-sandstone;
        inherit (project) cabal-sandstone cabal-fork cabal-sandstone-option-1 cabal-fork-option-1 cabal-sandstone-option-2 cabal-fork-option-2;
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
