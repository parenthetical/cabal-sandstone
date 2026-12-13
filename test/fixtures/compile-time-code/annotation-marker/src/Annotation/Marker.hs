{-# LANGUAGE DeriveDataTypeable #-}
module Annotation.Marker (Marker (..)) where

import Data.Data (Data)

newtype Marker = Marker String
  deriving (Data)
