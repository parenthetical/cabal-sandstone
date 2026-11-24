module Main (main) where

import Data.List.Split (splitOn)

main :: IO ()
main = print (splitOn "," "one,two,three")
