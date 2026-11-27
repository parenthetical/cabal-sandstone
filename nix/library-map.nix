# Writes the file for cabal-sandstone's --library-map: the names in
# haskell.nix's system-nixpkgs-map.nix, each with the dev and lib outputs
# of its packages and their propagated inputs, as deriving paths, so
# writing it doesn't build them. Names without packages, such as m or
# pthread, come with the toolchain.
#
# It also has the libs of haskell.nix's per-package rules
# (modules/configuration-nix.nix), by package and by component under
# Cabal's name for it (lib, exe:NAME, ...). A rule with mkForce replaces
# the libraries of the component's extra-libraries. Settings that aren't
# read, such as patches, are listed under settingsNotRead.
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

  # The rules need haskell.nix's module configuration only in settings
  # that aren't read here.
  packageRules = (import (haskellNix + "/modules/configuration-nix.nix") {
    inherit pkgs lib;
    config = throw "configuration-nix.nix: this setting needs haskell.nix's module configuration";
  }).packages;

  # Without haskell.nix's module system, mkIf and mkForce stay wrapped.
  # Null for a mkIf whose condition is false.
  unwrapped = setting:
    if setting._type or null == "if" then (if setting.condition then unwrapped setting.content else null)
    else if setting._type or null == "override" then unwrapped setting.content
    else setting;
  isForced = setting:
    setting._type or null == "override" || (setting._type or null == "if" && isForced setting.content);
  isPlainAttrs = value: builtins.isAttrs value && !(value ? _type) && !(lib.isDerivation value);

  # haskell.nix's components of a package's rule, by Cabal's names.
  componentsOf = components:
    lib.optionalAttrs (isPlainAttrs (components.library or null)) { lib = components.library; }
    // lib.concatMapAttrs
      (kind: cabalPrefix:
        lib.mapAttrs' (name: settings: lib.nameValuePair "${cabalPrefix}:${name}" settings)
          (lib.filterAttrs (_: isPlainAttrs) (components.${kind} or {})))
      { sublibs = "lib"; foreignlibs = "flib"; exes = "exe"; tests = "test"; benchmarks = "bench"; };

  # Null for libs under a false mkIf, libs that depend on the package's
  # version, and libs whose packages don't evaluate.
  ruleEntryOf = libsSetting:
    let
      libs = unwrapped libsSetting;
      entry = if libs == null || builtins.isFunction libs then null else entryOf libs;
    in
      if entry == null then null else entry // { replacesExtraLibraries = isForced libsSetting; };

  ruleEntriesOf = rule:
    lib.filterAttrs (_: entry: entry != null)
      (lib.mapAttrs (_: settings: if settings ? libs then ruleEntryOf settings.libs else null)
        (componentsOf (if isPlainAttrs rule then rule.components or {} else {})));

  # The paths of a rule's settings, down to values that are not plain
  # attribute sets. A setting that doesn't evaluate here is a path too.
  settingPaths = path: value:
    let forced = builtins.tryEval (isPlainAttrs value);
    in
      if forced.success && forced.value
      then lib.concatLists (lib.mapAttrsToList (name: settingPaths (path ++ [ name ])) value)
      else [ path ];

  ruleEntries = lib.filterAttrs (_: entries: entries != {}) (lib.mapAttrs (_: ruleEntriesOf) packageRules);

  # haskell.nix's attribute path of a component, from Cabal's name.
  componentPathOf = cabalName:
    let kindAndName = lib.splitString ":" cabalName;
    in
      if cabalName == "lib" then [ "library" ]
      else [
        ({ lib = "sublibs"; flib = "foreignlibs"; exe = "exes"; test = "tests"; bench = "benchmarks"; }.${lib.head kindAndName})
        (lib.last kindAndName)
      ];
  readPaths = lib.concatLists (lib.mapAttrsToList
    (package: entries: map (component: [ package "components" ] ++ componentPathOf component ++ [ "libs" ]) (lib.attrNames entries))
    ruleEntries);
in
pkgs.writeText "library-map.json" (builtins.toJSON {
  libraries = lib.filterAttrs (_: entry: entry != null) (lib.mapAttrs (_: entryOf) (haskellNixMap // additions));
  packages = ruleEntries;
  settingsNotRead = map (lib.concatStringsSep ".")
    (lib.filter (path: !(lib.elem path readPaths))
      (lib.concatLists (lib.mapAttrsToList (package: settingPaths [ package ]) packageRules)));
})
