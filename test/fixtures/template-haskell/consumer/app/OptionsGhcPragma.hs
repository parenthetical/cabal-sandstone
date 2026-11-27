{-# OPTIONS_GHC -XTemplateHaskell #-}
module OptionsGhcPragma (optionsGhcPragmaValue) where

import Doubling (doubled)

optionsGhcPragmaValue :: Integer
optionsGhcPragmaValue = $(doubled 3)
