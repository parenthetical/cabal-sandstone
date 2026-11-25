module Main (main) where

import GObjectNames (typeName)
import System.Exit (exitFailure)

main :: IO ()
main = do
  name <- typeName 24
  if name == "gint" then putStrLn "through the library: gint" else exitFailure
