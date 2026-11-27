# Writes the file that cabal-sandstone reads with --pkg-config-map: the
# modules of haskell.nix's pkg-config map, each with the outputs that a
# build with the module gets, as deriving paths, and the pkg-config
# program. Writing the map doesn't build any of the libraries.
#
# haskellNix: haskell.nix's source, whose lib/pkgconf-nixpkgs-map.nix
#   names the nixpkgs packages of each module.
# additions: modules to add or replace, by name, for the tests. A value is
#   a package, whose dev output has the .pc file in lib/pkgconfig or
#   share/pkgconfig, or { package; subpath; } with the directory of the
#   .pc file in the package's dev output.
# pkgConfig: the pkg-config program that configuring a unit runs.
{ pkgs, haskellNix, additions ? {}, pkgConfig ? pkgs.pkg-config }:

let
  inherit (pkgs) lib;

  derivingPath = output:
    "${builtins.unsafeDiscardOutputDependency output.drvPath}^${output.outputName or "out"}";

  # nixpkgs refuses to evaluate some packages here, such as those for
  # another platform, and a few of the map's entries aren't packages.
  evaluates = package: lib.isDerivation package && (builtins.tryEval package.drvPath).success;

  # stdenv gives a build the packages that its inputs propagate, so a .pc
  # file's Requires can name a module that only those have.
  withPropagated = packages: map (entry: entry.package) (builtins.genericClosure {
    startSet = map closureEntry packages;
    operator = entry:
      map closureEntry (lib.filter evaluates (lib.flatten (entry.package.propagatedBuildInputs or [])));
  });
  closureEntry = package: {
    key = builtins.unsafeDiscardStringContext (derivingPath (lib.getDev package));
    inherit package;
  };

  moduleEntry = packages: {
    derivingPaths = lib.unique (map (package: derivingPath (lib.getDev package)) (withPropagated packages));
  };

  haskellNixMap = import (haskellNix + "/lib/pkgconf-nixpkgs-map.nix") pkgs;

  haskellNixModules = lib.filterAttrs (_: entry: entry.derivingPaths != [])
    (lib.mapAttrs (_: packages: moduleEntry (lib.filter evaluates packages)) haskellNixMap);

  additionEntry = value:
    if lib.isDerivation value
      then moduleEntry [ value ]
      else moduleEntry [ value.package ] // { inherit (value) subpath; };
in
pkgs.writeText "pkg-config-map.json" (builtins.toJSON {
  pkgConfig = derivingPath pkgConfig;
  modules = haskellNixModules // lib.mapAttrs (_: additionEntry) additions;
}) // {
  # The packages of the given modules in haskell.nix's map, for a shell
  # with the same libraries.
  packagesOf = names: lib.unique (lib.filter evaluates (lib.concatMap (name: haskellNixMap.${name} or []) names));
}
