# A NixOS module that turns on the Nix features that cabal-sandstone's
# derivations need, installs the cabal fork and sets CABAL_BUILD_BACKEND
# for every login session.
{ cabal-fork, cabalSandstoneWith, pkgConfigMap }:
{ config, lib, pkgs, ... }:

let
  settings = config.programs.cabal-sandstone;
  buildBackend = cabalSandstoneWith {
    pkgConfigMap = pkgConfigMap {
      inherit pkgs;
      packages = settings.pkgConfigPackages;
      additions = settings.pkgConfigAdditions;
    };
    inherit (settings) systemDependencies;
  };
in
{
  options.programs.cabal-sandstone = {
    enable = lib.mkEnableOption "cabal with a build backend that compiles each Haskell module in a Nix derivation";

    pkgConfigPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ pkgs.zlib ];
      defaultText = lib.literalExpression "[ pkgs.zlib ]";
      description = ''
        Packages whose pkg-config modules, as their meta.pkgConfigModules
        lists them, units can name in pkgconfig-depends.
      '';
    };

    pkgConfigAdditions = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = lib.literalExpression ''{ "glib-2.0" = pkgs.glib; }'';
      description = ''
        pkg-config modules that the packages' metadata doesn't list, by
        module name. A value is a package whose dev output has the .pc file
        in lib/pkgconfig or share/pkgconfig, or { package; subpath; } with
        the directory of the .pc file in the package's dev output.
      '';
    };

    systemDependencies = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "[ (lib.getDev pkgs.lmdb) (lib.getLib pkgs.lmdb) ]";
      description = ''
        C libraries without a .pc file, and programs, that every unit gets:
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
