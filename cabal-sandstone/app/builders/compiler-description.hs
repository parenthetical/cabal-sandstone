module Main (main) where

import CabalSandstone.CompilerDescription (compilerDescriptionBuilder)
import CabalSandstone.Derivations (runBuilder)

main :: IO ()
main = runBuilder compilerDescriptionBuilder
