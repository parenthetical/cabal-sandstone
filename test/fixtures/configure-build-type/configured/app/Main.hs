{-# LANGUAGE CPP #-}
module Main (main) where

import Configured.Answer (answer)

main :: IO ()
main = print (answer + CONFIGURE_SCRIPT_ANSWER)
