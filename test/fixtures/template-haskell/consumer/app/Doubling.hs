{-# LANGUAGE TemplateHaskellQuotes #-}
module Doubling (doubled) where

import Language.Haskell.TH (Exp, Q)

doubled :: Integer -> Q Exp
doubled n = [| 2 * n |]
