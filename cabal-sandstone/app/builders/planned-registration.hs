module Main (main) where

import CabalSandstone.UnitPlan (plannedRegistrationBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder plannedRegistrationBuilder
