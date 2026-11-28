module Main (main) where

import System.Environment (getArgs)

import CabalSandstone.Build (buildCommand)
import CabalSandstone.BuildUnits (buildUnitsCommand, compilerDescriptionCommand, pkgConfigModulesCommand, unitEnvironmentCommand)

main :: IO ()
main = do
  arguments <- getArgs
  case arguments of
    -- What the cabal fork runs with CABAL_BUILD_BACKEND.
    ["build-backend", "compiler-description", link] -> compilerDescriptionCommand link
    ["build-backend", "pkg-config-modules"] -> pkgConfigModulesCommand
    ["build-backend", "unit-environment", planFile, unitId, environmentDirectory] ->
      unitEnvironmentCommand planFile unitId environmentDirectory
    ["build-backend", planFile, unitsFile] -> buildUnitsCommand planFile unitsFile
    -- Older versions of cabal pass the name of an external command as
    -- its first argument.
    "sandstone" : rest -> buildCommand rest
    _ -> buildCommand arguments
