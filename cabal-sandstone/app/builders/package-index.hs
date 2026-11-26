module Main (main) where

import CabalSandstone.PackageIndex (packageIndexBuilder)

main :: IO ()
main = packageIndexBuilder
