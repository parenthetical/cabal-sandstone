module Main (main) where

import CabalSandstone.PackageIndex (packageIndexBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder packageIndexBuilder
