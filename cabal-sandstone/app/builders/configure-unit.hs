module Main (main) where

import CabalSandstone.UnitPlan (configureUnitBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder configureUnitBuilder
