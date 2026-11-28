module Main (main) where

import CabalSandstone.UnitPlan (unitPlanBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder unitPlanBuilder
