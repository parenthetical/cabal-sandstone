# The test map with one more module, which no fixture uses.
let
  project = import ../. {};
in
import ../nix/pkg-config-map.nix (project.testPkgConfigMapArguments // {
  additions = { "cabal-sandstone-unused-module" = project.pkgs.libpng; };
})
