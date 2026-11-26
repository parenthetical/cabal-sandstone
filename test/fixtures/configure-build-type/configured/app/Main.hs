{-# LANGUAGE CPP #-}
module Main (main) where

main :: IO ()
main = print (CONFIGURE_SCRIPT_ANSWER :: Int)
