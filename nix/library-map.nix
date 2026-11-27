# Writes the file for cabal-sandstone's --library-map: the names in
# haskell.nix's system-nixpkgs-map.nix, each with the dev and lib outputs
# of its packages and their propagated inputs, as deriving paths, so
# writing it doesn't build them. Names without packages, such as m or
# pthread, come with the toolchain.
#
# haskellNix: haskell.nix's source.
# additions: names to add or replace, each with a package or a list of
#   packages.
{ pkgs, haskellNix, additions ? {} }:

let
  inherit (pkgs) lib;
  inherit (import ./package-outputs.nix { inherit lib; }) derivingPath evaluates withPropagated;

  haskellNixMap = import (haskellNix + "/lib/system-nixpkgs-map.nix") pkgs;

  # haskell.nix writes null for a library that comes with the toolchain.
  packagesOf = value: lib.filter (package: package != null) (lib.flatten (lib.toList value));

  libraryEntry = packages:
    let closure = withPropagated packages;
    in {
      includeOutputs = lib.unique (map (package: derivingPath (lib.getDev package)) closure);
      libraryOutputs = lib.unique (map (package: derivingPath (lib.getLib package)) closure);
    };

  # Null for a name whose packages don't evaluate, such as tensorflow's.
  entryOf = value:
    let
      packages = packagesOf value;
      evaluatingPackages = lib.filter evaluates packages;
    in
      if packages != [] && evaluatingPackages == [] then null else libraryEntry evaluatingPackages;
in
pkgs.writeText "library-map.json" (builtins.toJSON {
  libraries = lib.filterAttrs (_: entry: entry != null) (lib.mapAttrs (_: entryOf) (haskellNixMap // additions));
})
