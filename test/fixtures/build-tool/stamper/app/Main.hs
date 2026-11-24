-- | A preprocessor for @ghc -F -pgmF stamper@: it copies the module and
-- adds a definition of @stamp@.
module Main (main) where

import System.Environment (getArgs)

main :: IO ()
main = do
  [_originalName, input, output] <- getArgs
  source <- readFile input
  writeFile output (source ++ "\nstamp :: String\nstamp = \"stamped\"\n")
