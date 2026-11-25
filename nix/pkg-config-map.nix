# Writes the file that cabal-sandstone reads with --pkg-config-map: the
# pkg-config modules that packages can depend on, each with the output
# that has its .pc file as a deriving path. Writing the map doesn't
# build any of the libraries.
#
# packages: the packages whose meta.pkgConfigModules go into the map,
#   with their dev output.
# additions: modules that the metadata doesn't list, by name. A value is
#   a package, whose dev output has the .pc file in lib/pkgconfig or
#   share/pkgconfig, or { package; subpath; } with the directory of the
#   .pc file in the package's dev output.
# pkgConfig: the pkg-config program that configuring a unit runs.
{ pkgs, packages, additions ? {}, pkgConfig ? pkgs.pkg-config }:

let
  inherit (pkgs) lib;

  derivingPath = output:
    "${builtins.unsafeDiscardOutputDependency output.drvPath}^${output.outputName or "out"}";

  moduleEntry = value:
    if lib.isDerivation value
      then { derivingPath = derivingPath (lib.getDev value); }
      else { derivingPath = derivingPath (lib.getDev value.package); inherit (value) subpath; };

  listedModules = lib.listToAttrs (lib.concatMap
    (package: map (name: lib.nameValuePair name (moduleEntry package)) (package.meta.pkgConfigModules or []))
    packages);
in
pkgs.writeText "pkg-config-map.json" (builtins.toJSON {
  pkgConfig = derivingPath pkgConfig;
  modules = listedModules // lib.mapAttrs (_: moduleEntry) additions;
})
