module Main (main) where

import GObjectNames (typeName)

main :: IO ()
main = putStrLn =<< typeName 24
