module Main (main) where

import CabalSandstone.ProjectPlan (projectPlanBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder projectPlanBuilder
