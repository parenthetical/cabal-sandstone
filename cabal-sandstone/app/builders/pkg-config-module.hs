module Main (main) where

import CabalSandstone.PkgConfigMap (pkgConfigModuleBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder pkgConfigModuleBuilder
