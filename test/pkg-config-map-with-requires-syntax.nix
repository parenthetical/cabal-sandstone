# The test map with two modules. cabal-sandstone-requires-syntax.pc names
# the other one through a variable, and its Requires line ends in a
# comment that names a module that doesn't exist.
let
  project = import ../. {};
  inherit (project) pkgs;
  pcFile = name: text: pkgs.writeTextDir "lib/pkgconfig/${name}.pc" text;
in
import ../nix/pkg-config-map.nix (project.testPkgConfigMapArguments // {
  additions = {
    cabal-sandstone-requires-syntax = pcFile "cabal-sandstone-requires-syntax" ''
      required_flavour=inner

      Name: cabal-sandstone-requires-syntax
      Description: Names its requirement through a variable
      Version: 1.0
      Requires: cabal-sandstone-required-''${required_flavour} # cabal-sandstone-commented-out
    '';
    cabal-sandstone-required-inner = pcFile "cabal-sandstone-required-inner" ''
      Name: cabal-sandstone-required-inner
      Description: Required by cabal-sandstone-requires-syntax
      Version: 1.0
    '';
  };
})
