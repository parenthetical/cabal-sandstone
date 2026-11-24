module Main (main) where

import System.Environment (getArgs)

import CabalSandstone.Build (buildCommand)
import CabalSandstone.PackagePlan (packagePlanBuilder)

main :: IO ()
main = do
  arguments <- getArgs
  case arguments of
    ["builder", "package-plan"] -> packagePlanBuilder
    -- Older versions of cabal pass the name of an external command as
    -- its first argument.
    "sandstone" : rest -> buildCommand rest
    _ -> buildCommand arguments
