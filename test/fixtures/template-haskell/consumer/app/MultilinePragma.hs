{-# LANGUAGE ScopedTypeVariables,
             TemplateHaskell #-}
module MultilinePragma (multilinePragmaValue) where

import Doubling (doubled)

multilinePragmaValue :: Integer
multilinePragmaValue = $(doubled 2)
