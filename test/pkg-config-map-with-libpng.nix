# The test map with one more package, which no fixture uses.
let
  project = import ../. {};
  arguments = project.testPkgConfigMapArguments;
in
import ../nix/pkg-config-map.nix (arguments // { packages = arguments.packages ++ [ project.pkgs.libpng ]; })
