module Main (main) where

import CabalSandstone.PackageSkeleton (packageSkeletonBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder packageSkeletonBuilder
