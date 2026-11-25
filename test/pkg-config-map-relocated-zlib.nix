# The test map with zlib's .pc file in a directory that only the entry's
# subpath names.
let
  project = import ../. {};
  inherit (project) pkgs;
  arguments = project.testPkgConfigMapArguments;
  zlibWithRelocatedPcFile = pkgs.runCommand "zlib-pc-relocated" {} ''
    mkdir -p $out/pc
    cp ${pkgs.zlib.dev}/share/pkgconfig/zlib.pc $out/pc/
  '';
in
import ../nix/pkg-config-map.nix (arguments // {
  additions = arguments.additions // { zlib = { package = zlibWithRelocatedPcFile; subpath = "pc"; }; };
})
