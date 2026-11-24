module Main (main) where

import Paths_motd (getDataFileName)

main :: IO ()
main = getDataFileName "message.txt" >>= readFile >>= putStr
