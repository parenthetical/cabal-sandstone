module Main (main) where

import System.Environment (getArgs)

import CabalSandstone.Build (buildCommand)
import CabalSandstone.BuildUnits (buildUnitsCommand, pkgConfigModulesCommand, unitEnvironmentCommand)
import CabalSandstone.CompilerDescription (compilerDescriptionBuilder)
import CabalSandstone.HaskellModuleBuilder (haskellModuleBuilder)
import CabalSandstone.InstallUnit (installUnitBuilder)
import CabalSandstone.PackageIndex (packageIndexBuilder)
import CabalSandstone.PackageSkeleton (packageSkeletonBuilder)
import CabalSandstone.PackageSource (unpackSourceBuilder)
import CabalSandstone.PkgConfigMap (pkgConfigModuleBuilder)
import CabalSandstone.Project (projectBuilder)
import CabalSandstone.ProjectPlan (projectPlanBuilder)
import CabalSandstone.UnitPlan (configureUnitBuilder, plannedRegistrationBuilder, unitPlanBuilder)

main :: IO ()
main = do
  arguments <- getArgs
  case arguments of
    ["builder", "compiler-description"] -> compilerDescriptionBuilder
    ["builder", "package-index"] -> packageIndexBuilder
    ["builder", "unpack-source"] -> unpackSourceBuilder
    ["builder", "project-plan"] -> projectPlanBuilder
    ["builder", "project"] -> projectBuilder
    ["builder", "package-skeleton"] -> packageSkeletonBuilder
    ["builder", "configure-unit"] -> configureUnitBuilder
    ["builder", "planned-registration"] -> plannedRegistrationBuilder
    ["builder", "unit-plan"] -> unitPlanBuilder
    ["builder", "install-unit"] -> installUnitBuilder
    ["builder", "pkg-config-module"] -> pkgConfigModuleBuilder
    -- What the cabal fork runs with CABAL_HASKELL_MODULE_BUILDER.
    ["compile-haskell-modules", commandsFile] -> haskellModuleBuilder commandsFile
    -- What the cabal fork runs with CABAL_BUILD_BACKEND.
    ["build-backend", "pkg-config-modules"] -> pkgConfigModulesCommand
    ["build-backend", "unit-environment", planFile, unitId, environmentDirectory] ->
      unitEnvironmentCommand planFile unitId environmentDirectory
    ["build-backend", planFile, unitsFile] -> buildUnitsCommand planFile unitsFile
    -- Older versions of cabal pass the name of an external command as
    -- its first argument.
    "sandstone" : rest -> buildCommand rest
    _ -> buildCommand arguments
