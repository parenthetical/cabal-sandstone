# Evaluates a NixOS configuration with the flake's module, without building
# it, and returns the backend that the module sets and the assertions that
# fail.
#
# Usage: nix-instantiate --eval --strict --read-write-mode -E 'import ./test/nixos-module-evaluation.nix {}'
#
# --read-write-mode lets Nix build the cabal2nix derivations that the
# evaluation imports from, which a new flake input needs.
{ extraSettings ? {} }:
let
  repository = ./..;
  flake = builtins.getFlake (toString repository);
  pkgs = (import repository {}).pkgs;
  nixos = import "${pkgs.path}/nixos/lib/eval-config.nix" {
    system = "x86_64-linux";
    modules = [
      flake.nixosModules.default
      {
        programs.cabal-sandstone = {
          enable = true;
          libraryAdditions = { pcre = pkgs.pcre; };
        } // extraSettings;
        boot.loader.grub.enable = false;
        fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
        system.stateVersion = "26.05";
      }
    ];
  };
in {
  buildBackend = nixos.config.environment.sessionVariables.CABAL_BUILD_BACKEND;
  failedAssertions = map (assertion: assertion.message) (builtins.filter (assertion: !assertion.assertion) nixos.config.assertions);
}
