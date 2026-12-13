{-# OPTIONS_GHC -fplugin=NoOp.Plugin #-}
module PragmaPlugin (pragmaPluginValue) where

pragmaPluginValue :: Int
pragmaPluginValue = 2
