module Main (main) where

import System.Environment (getArgs)

import CabalSandstone.Build (buildCommand)
import CabalSandstone.BuildUnits (buildUnitsCommand, compilerDescriptionCommand, installExecutableCommand, packageDatabaseCommand, pkgConfigModulesCommand, unitEnvironmentCommand)

main :: IO ()
main = do
  arguments <- getArgs
  case arguments of
    -- What the cabal fork runs with CABAL_BUILD_BACKEND.
    ["build-backend", "compiler-description", link] -> compilerDescriptionCommand link
    ["build-backend", "pkg-config-modules"] -> pkgConfigModulesCommand
    ["build-backend", "install-executable"] -> installExecutableCommand
    ["build-backend", "unit-environment"] -> unitEnvironmentCommand
    ["build-backend", "package-database"] -> packageDatabaseCommand
    ["build-backend", "build-units"] -> buildUnitsCommand
    -- Older versions of cabal pass the name of an external command as
    -- its first argument.
    "sandstone" : rest -> buildCommand rest
    _ -> buildCommand arguments
