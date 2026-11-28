module Main (main) where

import CabalSandstone.PackageSource (unpackSourceBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder unpackSourceBuilder
