module Main (main) where

import ExtraSources

main :: IO ()
main = do
  putStrLn ("C: " <> show fromC)
  putStrLn ("C++: " <> show fromCxx)
  putStrLn ("assembly: " <> show fromAssembly)
  putStrLn ("Cmm: " <> show fromCmm)
