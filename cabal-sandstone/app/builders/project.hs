module Main (main) where

import CabalSandstone.Project (projectBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder projectBuilder
