module Main (main) where

import CabalSandstone.UnitPlan (replCallBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder replCallBuilder
