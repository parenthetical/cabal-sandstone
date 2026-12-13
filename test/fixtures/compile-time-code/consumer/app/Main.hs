module Main (main) where

import Annotated (annotatedValue)
import CommandLinePlugin (commandLinePluginValue)
import PragmaPlugin (pragmaPluginValue)

main :: IO ()
main = print (commandLinePluginValue + pragmaPluginValue + annotatedValue)
