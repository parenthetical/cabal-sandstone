# A NixOS module that turns on the Nix features that cabal-sandstone's
# derivations need, installs the cabal fork and sets CABAL_BUILD_BACKEND
# for every login session.
# pkgConfigMap and libraryMap are nix/pkg-config-map.nix and
# nix/library-map.nix with haskellNix already applied.
{ cabal-fork, cabalSandstoneWith, pkgConfigMap, libraryMap }:
{ config, lib, pkgs, ... }:

let
  settings = config.programs.cabal-sandstone;
  buildBackend = cabalSandstoneWith {
    pkgConfigMap = pkgConfigMap {
      inherit pkgs;
      additions = settings.pkgConfigAdditions;
    };
    libraryMap = libraryMap {
      inherit pkgs;
      additions = settings.libraryAdditions;
    };
    inherit (settings) systemDependencies;
  };
in
{
  imports = [
    (lib.mkRemovedOptionModule [ "programs" "cabal-sandstone" "pkgConfigPackages" ]
      "The pkg-config map has every module of haskell.nix's map; programs.cabal-sandstone.pkgConfigAdditions adds others.")
  ];

  options.programs.cabal-sandstone = {
    enable = lib.mkEnableOption "cabal with a build backend that compiles each Haskell module in a Nix derivation";

    pkgConfigAdditions = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = lib.literalExpression "{ quantlib = pkgs.quantlib; }";
      description = ''
        pkg-config modules to add to haskell.nix's map or replace in it,
        by module name. A value is a package whose dev output has the .pc
        file in lib/pkgconfig or share/pkgconfig, or { package; subpath; }
        with the directory of the .pc file in the package's dev output.
      '';
    };

    libraryAdditions = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = lib.literalExpression "{ pcre = pkgs.pcre; }";
      description = ''
        extra-libraries names to add to haskell.nix's map or replace in
        it. A value is a package or a list of packages; a unit that names
        the library gets their include and lib directories.
      '';
    };

    systemDependencies = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "[ (lib.getDev pkgs.lmdb) (lib.getLib pkgs.lmdb) ]";
      description = ''
        C libraries that neither map has, and programs, that every unit gets:
        their bin directories go on PATH, include on C_INCLUDE_PATH and lib
        on LIBRARY_PATH. A library with a separate dev output needs both
        outputs. Changing this list compiles every module again.
      '';
    };
  };

  config = lib.mkIf settings.enable {
    assertions = [ {
      assertion = lib.versionAtLeast config.nix.package.version "2.36";
      message = "programs.cabal-sandstone needs Nix 2.36 or later as nix.package, for the builder-rpc-v0 system feature. nixpkgs-unstable has nixVersions.nix_2_36.";
    } ];

    nix.settings = {
      experimental-features = [ "ca-derivations" "dynamic-derivations" ];
      extra-system-features = [ "builder-rpc-v0" ];
    };

    environment.systemPackages = [ cabal-fork ];
    # PAM sets session variables, so programs that the desktop starts get
    # it too, not only shells.
    environment.sessionVariables.CABAL_BUILD_BACKEND = "${buildBackend}/bin/cabal-sandstone-build-backend";
  };
}
