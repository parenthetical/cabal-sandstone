# cabal-sandstone 🤖

cabal-sandstone makes `cabal build` compile every Haskell module in a
separate Nix build. Nix keeps the output of each build in the Nix store
(`/nix/store`) and reuses it whenever the same build with the same inputs
comes up again. So each module of your project and of its Hackage
dependencies is compiled once per machine, and later builds reuse it, in
this project and in any other project that needs the same module.

It has two parts. The first is a fork of cabal-install, in the
[cabal](cabal) submodule. cabal plans the project as usual: it reads
`cabal.project`, runs the solver and works out which units to build. A
unit is cabal's term for one component of one package, such as a library,
an executable or a test suite. Normally cabal would now compile each unit
itself. The fork can pass the plan to an external program instead, the
*build backend*, which the environment variable `CABAL_BUILD_BACKEND`
names
([ProjectOrchestration.hs:292](cabal/cabal-install/src/Distribution/Client/ProjectOrchestration.hs#L292)).

The second part is that backend, `cabal-sandstone-build-backend`
([BuildUnits.hs](cabal-sandstone/src/CabalSandstone/BuildUnits.hs)). For
the units in the plan it writes Nix derivations. A derivation is Nix's
description of one build step: its inputs, the command to run and its
outputs. Each module gets a derivation that compiles it, and each unit
gets one that links and installs it. The per-module derivations are
written by [sandstone](https://github.com/obsidiansystems/sandstone), a
library from Obsidian Systems that turns a GHC module graph into Nix
derivations. The backend then runs `nix build` and links each unit's
output into `dist-newstyle/build-backend`, inside cabal's usual build
directory. cabal's other commands look there, so `cabal test`, `cabal run`,
`cabal bench` and `cabal list-bin` work as before. `cabal repl` loads the
target's own modules into GHCi on your machine as usual and takes its
dependencies from the backend.

## What you get

- A module that was compiled before with the same inputs isn't compiled
  again, in any checkout of any project on the machine. A module's inputs
  are its source file, the compiler, the compiler flags and the interfaces
  of the modules it imports. So when you make a new clone or `git worktree`
  of a project that was built before, `cabal build` compiles nothing: the
  backend only creates the links in `dist-newstyle`.
- After an edit, the edited module is compiled again, and after that only
  the modules that import a module whose interface changed. For each module,
  GHC writes an interface file (`.hi`) that describes what the module
  exports, and the modules that import it are compiled against that file.
  The compile derivations are content-addressed: Nix names their outputs
  after their contents, not after their inputs. So when an edit leaves the
  interface file byte for byte the same, the modules that import it have
  the same inputs as before, and Nix reuses their outputs. This is known as
  early cutoff.

  Early cutoff needs GHC 9.14 or later. An interface file also contains the
  hash of the module's source file and other data that only GHC's own
  recompilation check reads, so with older compilers every edit changes the
  interface file. Then each module that imports the edited module, directly
  or through other modules, is compiled again. GHC 9.14 can leave that data
  out with the flag `-fno-write-if-self-recomp`, which the backend passes
  ([UnitPlan.hs:350](cabal-sandstone/src/CabalSandstone/UnitPlan.hs#L350)).
  With an older compiler the backend stops with an error
  ([CompilerDescription.hs:46](cabal-sandstone/src/CabalSandstone/CompilerDescription.hs#L46)).

## Using it on NixOS

The backend needs Nix 2.36 or later as the system's Nix daemon, with these
features turned on:

- `ca-derivations` (experimental): content-addressed derivations, which
  give the early cutoff described above.
- `dynamic-derivations` (experimental): a derivation whose output is
  another derivation, which Nix then builds. The backend needs this because
  a unit's module graph isn't known before a build has configured the unit
  with Cabal and run `ghc -M` to list the imports of its modules. So the
  per-module derivations are written by a build.
- The system feature `builder-rpc-v0`: it lets a running build add
  derivations to the store through the Nix daemon. The builds that write
  the per-module derivations need it.

This repository's flake has a NixOS module,
[nix/nixos-module.nix](nix/nixos-module.nix), that turns these features
on, puts the fork's `cabal` in `environment.systemPackages` and sets
`CABAL_BUILD_BACKEND` for every login session. The Nix version is up to
you: nixos-26.05 has Nix up to 2.34, so take Nix 2.36 from
nixpkgs-unstable. In the flake of your NixOS configuration:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    cabal-sandstone.url = "github:parenthetical/cabal-sandstone";
  };

  outputs = { nixpkgs, nixpkgs-unstable, cabal-sandstone, ... }: {
    nixosConfigurations.my-machine = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        cabal-sandstone.nixosModules.default
        {
          nix.package = nixpkgs-unstable.legacyPackages.x86_64-linux.nixVersions.nix_2_36;
          programs.cabal-sandstone.enable = true;
        }
      ];
    };
  };
}
```

If `nix.package` is older than 2.36, the module makes `nixos-rebuild` fail
with an error that says so. Its other options are for C libraries, see
[Limits](#limits).

`nix flake update cabal-sandstone` picks up later commits.

The variable is set when you log in, so log out and in again after the
first switch. After that, `cabal update` and `cabal build` work as usual.
`cabal update` downloads Hackage's package index as before: the solver uses
it, and the backend checks each Hackage package that it fetches against the
hash in that index ([Project.hs:198](cabal-sandstone/src/CabalSandstone/Project.hs#L198)).
cabal has to find a GHC from the Nix store, see [Limits](#limits).

Some things can come first on `PATH` and hide the programs that the module
installs:

- Another `cabal`, from your user profile, from home-manager or from a
  project's development shell. The fork is a complete cabal-install, so
  remove the other one. A development shell can take `cabal-fork` from
  this repository's flake instead.
- An older `nix` in your user profile. The backend runs the `nix` on
  `PATH`, so that one has to be 2.36 too.

When `CABAL_BUILD_BACKEND` is unset or empty, the fork builds everything
itself, like cabal-install does. `CABAL_BUILD_BACKEND= cabal build` does
that for one command. Turning the backend on or off makes cabal build the
project's local packages again once, because cabal keeps a separate build
status for each case
([PackageFileMonitor.hs:68](cabal/cabal-install/src/Distribution/Client/ProjectBuilding/PackageFileMonitor.hs#L68)).

The links in `dist-newstyle/build-backend` are garbage collector roots, so
`nix-collect-garbage` doesn't delete the outputs that a project uses.
Once you delete `dist-newstyle`, the next garbage collection can remove
them, unless another project's links still point at them.

## Building from a checkout

Clone with `git clone --recurse-submodules`, or run `git submodule update
--init --recursive` in a checkout: the forks are submodules, and hnix-store
has a submodule of its own, the Nix repository, whose test data its Nix
expressions read. `nix-build -A cabal-sandstone` then builds the tool from
the checkout, and `nix build .#cabal-sandstone` from the branches that
[flake.lock](flake.lock) names.

## Limits

- It runs on x86_64-linux only, because the backend writes all its
  derivations for that system.
- The compiler has to be in the Nix store, because the derivations run
  the same compiler that cabal planned with. The backend takes the `ghc`
  from cabal's plan, which is the `ghc` on `PATH` unless `with-compiler`
  says otherwise, and follows its symlinks. If the result isn't in
  `/nix/store`, the backend stops with "the compiler is not in the Nix
  store" ([BuildUnits.hs:154](cabal-sandstone/src/CabalSandstone/BuildUnits.hs#L154)).
  A GHC from nixpkgs, such as `haskell.compiler.ghc9141`, works. A GHC
  from ghcup or from another Linux distribution's packages doesn't.
- A local package with `build-type: Simple` is built from the files that
  `cabal sdist` puts in its source tarball, not from its whole directory
  ([Build.hs:148](cabal-sandstone/src/CabalSandstone/Build.hs#L148)). So a
  file that a Template Haskell splice or a CPP `#include` reads has to be
  listed in `extra-source-files` or `data-files`, as it has to be for a
  Hackage upload. Without that the build fails, even though plain cabal,
  which builds in the package's directory, works. A package of another
  build type gets every file in its directory that git tracks or doesn't
  ignore.
- A package with a custom `Setup.hs` or `build-type: Hooks` is built whole
  in one derivation, by its own `Setup` program or hooks
  ([Project.hs:128](cabal-sandstone/src/CabalSandstone/Project.hs#L128)),
  because that code can do anything when it builds. So it doesn't get
  per-module caching: an edit compiles the whole package again, and the
  units that depend on it wait until all of it is installed. Packages with
  `build-type: Simple` or `Configure` are built per module.
- A package that binds a C library usually names it in `pkgconfig-depends`,
  and cabal normally asks the system's `pkg-config` where that library is.
  The Nix builds run in a sandbox that can't see your system's libraries,
  so the backend has to know which Nix package provides each pkg-config
  module. It reads that from a map of pkg-config modules to Nix packages
  ([nix/pkg-config-map.nix](nix/pkg-config-map.nix)), which has every
  module of haskell.nix's `lib/pkgconf-nixpkgs-map.nix`. cabal's solver
  treats a module that isn't in the map as missing. The map also names
  the `pkg-config` that units configure with, pkgconf by default, and the
  backend runs it to read each module's `Requires`.
- A C library that a package names in `extra-libraries` comes from a
  second map, of library names to Nix packages
  ([nix/library-map.nix](nix/library-map.nix)), which has the names of
  haskell.nix's `lib/system-nixpkgs-map.nix`. The same file has the
  `libs` and `build-tools` of haskell.nix's per-package rules
  (`modules/configuration-nix.nix`), for packages whose cabal file
  doesn't name everything they need, such as X11's Xinerama,
  postgresql-libpq-configure's `pg_config` or gnutls's `c2hs`. A rule's
  build tools go on the unit's `PATH` with its own; a Haskell build tool
  comes from nixpkgs' `haskellPackages`. A unit gets the `include`
  and `lib` directories of its own libraries as `--extra-include-dirs`
  and `--extra-lib-dirs`, and Cabal records them in a library's
  registration, so the units that depend on it link against them too.
  Cabal doesn't pass those flags to a configure script, so the unit's
  configure and install derivations also put the libraries' `bin`,
  `include` and `lib` directories on `PATH`, `C_INCLUDE_PATH` and
  `LIBRARY_PATH`. A name that the map doesn't have adds nothing.
- With the NixOS module, `programs.cabal-sandstone.pkgConfigAdditions` and
  `libraryAdditions` add entries to the two maps or replace them, by name:

  ```nix
  programs.cabal-sandstone = {
    enable = true;
    pkgConfigAdditions = { quantlib = pkgs.quantlib; };
    libraryAdditions = { pcre = pkgs.pcre; };
  };
  ```
- A C library that neither map has, and a program that a build runs, go
  in `programs.cabal-sandstone.systemDependencies`. The module passes them to
  the backend as `CABAL_SANDSTONE_SYSTEM_DEPENDENCIES`. Every unit gets
  all of them: their `bin` directories go on `PATH`, `include` on
  `C_INCLUDE_PATH` and `lib` on `LIBRARY_PATH`
  ([SystemDependencies.hs](cabal-sandstone/src/CabalSandstone/SystemDependencies.hs)).
  A library with a separate dev output needs both outputs, for example
  `[ (lib.getDev pkgs.lmdb) (lib.getLib pkgs.lmdb) ]`. Each compile
  derivation takes the list as an input
  ([UnitPlan.hs:490](cabal-sandstone/src/CabalSandstone/UnitPlan.hs#L490)),
  so changing it compiles every module again.
- `cabal install` doesn't use the backend. It builds and installs the way
  cabal-install always does, in cabal's own store.

## Planning inside Nix: `cabal sandstone`

The tool has a second way in, without the cabal fork's
`CABAL_BUILD_BACKEND`. `cabal-sandstone` on its own (or `cabal sandstone`,
as a cabal external command) not only builds packages in modules with
fine-grained derivations, as before, but it also *plans* the project
within a derivation, too. Cabal's solver and elaboration run inside the
build, so nothing about the plan is read from the machine it runs on
([Build.hs](cabal-sandstone/src/CabalSandstone/Build.hs)).

In this mode, cabal-sandstone writes a derivation that describes
the compiler, one that solves and elaborates the project against a
pinned Hackage index, and a dynamic derivation that writes the units'
derivations. The compiler, the package index, the pkg-config map and the
library map are taken as derivations (`DRV^out`), not as paths that have
to be built first; `cabal-sandstone --help` lists them. The tool that
`nix-build -A cabal-sandstone` builds has defaults for all of them,
so in a project's directory

```sh
cabal-sandstone
```

builds the project and links the result to `./result`.

`cabal sandstone` runs `nix build` on these derivations itself, for
convenience, but this mode shines with `--dry-run`, which writes the
derivations without building them and prints the one that writes the
project's derivations. Run as the builder of a derivation, it makes that
derivation its output, so a hand-written dynamic derivation can plan a
project inside Nix, as [test/dry-run-derivation.nix](test/dry-run-derivation.nix)
does:

```nix
let
  # A derivation's output as cabal-sandstone takes it, DRV^OUTPUT, so that
  # Nix builds it when it builds the project instead of before.
  derivingPath = output:
    "${builtins.unsafeDiscardOutputDependency output.drvPath}^${output.outputName or "out"}";
in
# Not stdenv.mkDerivation: its setup needs $out, and this derivation has
# none, because its output comes through the builder RPC instead.
derivation {
  # The output is the derivation that cabal-sandstone writes, project.drv,
  # so it has that derivation's file name.
  name = "project.drv.drv";
  inherit (pkgs.stdenv.hostPlatform) system;
  builder = pkgs.writeShellScript "plan-project" ''
    exec ${cabal-sandstone}/bin/cabal-sandstone --dry-run \
      --ghc ${derivingPath pkgs.haskell.compiler.ghc9141} \
      --package-index ${derivingPath allCabalHashes} \
      --pkg-config-map ${derivingPath pkgConfigMap} \
      --library-map ${derivingPath libraryMap} \
      ${./my-project}
  '';
  # cabal-sandstone adds derivations to the store and makes one of them
  # this derivation's output, which the Nix fork's builder RPC lets it do.
  requiredSystemFeatures = [ "builder-rpc-v0" ];
  __contentAddressed = true;
  outputHashMode = "text";
  outputHashAlgo = "sha256";
}
```

Here `allCabalHashes` is an all-cabal-hashes archive, such as nixpkgs'
`all-cabal-hashes`, and `pkgConfigMap` and `libraryMap` are what
[nix/pkg-config-map.nix](nix/pkg-config-map.nix) and
[nix/library-map.nix](nix/library-map.nix) write. Its output writes the project's derivations, and their output is the
project, three levels down. `nix build` takes two of them at most, so
`nix build "$(nix-instantiate project.nix)^out^out"` gives the derivation
that links the project, and `nix build` of its `^out` builds it;
`builtins.outputOf` three times gives it to another derivation
([test/dry-run-derivation.sh](test/dry-run-derivation.sh) tests it).

A `source-repository-package` needs its hash in a
`cabal-sandstone.lock.json` next to `cabal.project`. The Nix daemon needs
the `ca-derivations` and `dynamic-derivations` experimental features. This
is the mode most of the tests use ([test/build-fixture.sh](test/build-fixture.sh)).
Project files that `cabal.project` imports aren't all found yet.
