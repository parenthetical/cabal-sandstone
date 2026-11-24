module Main (main) where

import Data.Aeson (encode)
import qualified Data.ByteString.Lazy.Char8 as L

main :: IO ()
main = L.putStrLn (encode [1 :: Int, 2, 3])
