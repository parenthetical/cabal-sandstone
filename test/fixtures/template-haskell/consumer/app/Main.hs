{-# LANGUAGE TemplateHaskell #-}
module Main (main) where

import Doubling (doubled)
import Generator (factorial)
import Language.Haskell.TH (litE, runIO, stringL)
import LowercasePragma (lowercasePragmaValue)
import MultilinePragma (multilinePragmaValue)
import OptionsGhcPragma (optionsGhcPragmaValue)
import PackageDirectory (packageCabalFileName)

main :: IO ()
main = do
  print ($(factorial 5) + $(doubled 4) :: Integer)
  -- The cabal file doesn't state this file, but a splice can read it.
  putStrLn $(litE . stringL . takeWhile (/= '\n') =<< runIO (readFile "consumer.cabal"))
  print [lowercasePragmaValue, multilinePragmaValue, optionsGhcPragmaValue]
  putStrLn $(packageCabalFileName)
