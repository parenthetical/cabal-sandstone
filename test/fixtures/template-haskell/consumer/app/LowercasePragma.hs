{-# language TemplateHaskell #-}
module LowercasePragma (lowercasePragmaValue) where

import Doubling (doubled)

lowercasePragmaValue :: Integer
lowercasePragmaValue = $(doubled 1)
