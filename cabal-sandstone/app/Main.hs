module Main (main) where

import System.Environment (getArgs)

import CabalSandstone.Build (buildCommand)
import CabalSandstone.CompilerDescription (compilerDescriptionBuilder)
import CabalSandstone.InstallUnit (installUnitBuilder)
import CabalSandstone.PackageIndex (packageIndexBuilder)
import CabalSandstone.PackageSource (unpackSourceBuilder)
import CabalSandstone.Project (projectBuilder)
import CabalSandstone.ProjectPlan (projectPlanBuilder)
import CabalSandstone.UnitPlan (unitPlanBuilder)

main :: IO ()
main = do
  arguments <- getArgs
  case arguments of
    ["builder", "compiler-description"] -> compilerDescriptionBuilder
    ["builder", "package-index"] -> packageIndexBuilder
    ["builder", "unpack-source"] -> unpackSourceBuilder
    ["builder", "project-plan"] -> projectPlanBuilder
    ["builder", "project"] -> projectBuilder
    ["builder", "unit-plan"] -> unitPlanBuilder
    ["builder", "install-unit"] -> installUnitBuilder
    -- Older versions of cabal pass the name of an external command as
    -- its first argument.
    "sandstone" : rest -> buildCommand rest
    _ -> buildCommand arguments
