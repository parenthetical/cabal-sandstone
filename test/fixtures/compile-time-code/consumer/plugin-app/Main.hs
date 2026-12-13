module Main (main) where

import CommandLinePlugin (commandLinePluginValue)

main :: IO ()
main = print commandLinePluginValue
