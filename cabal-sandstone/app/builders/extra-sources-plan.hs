module Main (main) where

import CabalSandstone.ExtraSources (extraSourcesPlanBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder extraSourcesPlanBuilder
