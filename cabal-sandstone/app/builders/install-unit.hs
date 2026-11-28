module Main (main) where

import CabalSandstone.InstallUnit (installUnitBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder installUnitBuilder
