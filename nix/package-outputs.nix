# Helpers for naming packages, shared by the expressions that write the
# tool's maps.
{ lib }:

rec {
  derivingPath = output:
    "${builtins.unsafeDiscardOutputDependency output.drvPath}^${output.outputName or "out"}";

  # nixpkgs refuses to evaluate some packages here, such as those for
  # another platform, and a few of haskell.nix's entries aren't packages.
  evaluates = package: lib.isDerivation package && (builtins.tryEval package.drvPath).success;

  # stdenv gives a build what its inputs propagate, so a .pc file's
  # Requires or a library's headers can name a package that only those
  # have.
  withPropagated = packages: map (entry: entry.package) (builtins.genericClosure {
    startSet = map closureEntry packages;
    operator = entry:
      map closureEntry (lib.filter evaluates (lib.flatten (entry.package.propagatedBuildInputs or [])));
  });
  closureEntry = package: {
    key = builtins.unsafeDiscardStringContext (derivingPath (lib.getDev package));
    inherit package;
  };
}
