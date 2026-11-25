module Main (main) where

import Paths_motd (getDataFileName)

main :: IO ()
main = mapM_ (\file -> getDataFileName file >>= readFile >>= putStr) ["message.txt", "Template.hs"]
