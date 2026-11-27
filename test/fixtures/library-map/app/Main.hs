module Main (main) where

import SodiumVersion (sodiumVersion)

main :: IO ()
main = do
  version <- sodiumVersion
  putStrLn ("linked with libsodium " ++ takeWhile (/= '.') version)
