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
  ([UnitPlan.hs:348](cabal-sandstone/src/CabalSandstone/UnitPlan.hs#L348)).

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

`nix-command` and `flakes` are only for the `nix profile` command below.
These settings belong to the daemon, so they go in the NixOS
configuration, not in home-manager. nixos-26.05 has Nix up to 2.34, so take
Nix 2.36 from nixos-unstable, for example through a second nixpkgs input
of your system flake:

```nix
nix.package = pkgs.nixVersions.nix_2_36;  # from nixos-unstable
nix.settings = {
  experimental-features = [ "nix-command" "flakes" "ca-derivations" "dynamic-derivations" ];
  extra-system-features = [ "builder-rpc-v0" ];
};
```

After `nixos-rebuild switch`, the `nix` command on `PATH` is 2.36 too. The
backend runs that `nix`, so make sure that an older one in your user
profile doesn't come first on `PATH`.

Next, clone this repository with its submodules and install two packages
from its flake:

- `cabal-fork`: the fork's `cabal`. It is a complete cabal-install, so
  remove any other cabal-install from your profile first; both provide
  `bin/cabal`.
- `cabal-sandstone`: the backend, as `bin/cabal-sandstone-build-backend`.

The flake builds the forks of cabal, sandstone and hnix-store from the
submodule checkouts, so it only works from a local clone made with
`--recurse-submodules`, not from a remote flake URL. Cloning needs SSH
access to code.obsidian.systems.

```sh
git clone --recurse-submodules git@code.obsidian.systems:src/cabal-build-with-sandstone.git
nix profile add ./cabal-build-with-sandstone#cabal-fork ./cabal-build-with-sandstone#cabal-sandstone
export CABAL_BUILD_BACKEND=$HOME/.nix-profile/bin/cabal-sandstone-build-backend
```

Put the `export` line in your shell's startup file, or set the variable
with home-manager's `home.sessionVariables`, so that every shell that runs
cabal has it.

After that, `cabal update` and `cabal build` work as usual. `cabal update`
downloads Hackage's package index as before: the solver uses it, and the
backend checks each Hackage package that it fetches against the hash in
that index ([Project.hs:198](cabal-sandstone/src/CabalSandstone/Project.hs#L198)).
cabal has to find a GHC from the Nix store, see [Limits](#limits).

Without `CABAL_BUILD_BACKEND`, the fork builds everything itself, like
cabal-install does. Turning the variable on or off makes cabal build the
project's local packages again once, because cabal keeps a separate build
status for each case
([PackageFileMonitor.hs:68](cabal/cabal-install/src/Distribution/Client/ProjectBuilding/PackageFileMonitor.hs#L68)).

The links in `dist-newstyle/build-backend` are garbage collector roots, so
`nix-collect-garbage` doesn't delete the outputs that a project uses.
Once you delete `dist-newstyle`, the next garbage collection can remove
them, unless another project's links still point at them.

## Limits

- It runs on x86_64-linux only, because the backend writes all its
  derivations for that system.
- The compiler has to be in the Nix store, because the derivations run
  the same compiler that cabal planned with. The backend takes the `ghc`
  from cabal's plan, which is the `ghc` on `PATH` unless `with-compiler`
  says otherwise, and follows its symlinks. If the result isn't in
  `/nix/store`, the backend stops with "the compiler is not in the Nix
  store" ([BuildUnits.hs:150](cabal-sandstone/src/CabalSandstone/BuildUnits.hs#L150)).
  A GHC from nixpkgs, such as `haskell.compiler.ghc9141`, works. A GHC
  from ghcup or from another Linux distribution's packages doesn't.
- A package that binds a C library usually names it in `pkgconfig-depends`,
  and cabal normally asks the system's `pkg-config` where that library is.
  The Nix builds run in a sandbox that can't see your system's libraries,
  so the backend has to know which Nix package provides each pkg-config
  module. It reads that from a map, which `CABAL_SANDSTONE_PKG_CONFIG_MAP`
  names. The installed backend sets a default map, which has only zlib,
  glib, libffi, pcre2 and libsysprof-capture ([default.nix:156](default.nix#L156)).
  For other libraries, build your own backend with the flake's
  `lib.x86_64-linux.pkgConfigMap` ([nix/pkg-config-map.nix](nix/pkg-config-map.nix)),
  which makes a map from nixpkgs packages, and
  `lib.x86_64-linux.cabalSandstoneWith` ([default.nix:106](default.nix#L106)),
  which builds the backend with that map as its default. The comment at
  [flake.nix:42](flake.nix#L42) has an example. Then point
  `CABAL_BUILD_BACKEND` at that package's `bin/cabal-sandstone-build-backend`.
- `cabal install` doesn't use the backend. It builds and installs the way
  cabal-install always does, in cabal's own store.
