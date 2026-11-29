module Main (main) where

import CabalSandstone.PackageDatabase (packageDatabaseBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder packageDatabaseBuilder
