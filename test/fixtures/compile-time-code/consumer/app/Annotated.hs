module Annotated (annotatedValue) where

import Annotation.Marker (Marker (..))
import HomeMarker (homeMarker)

{-# ANN module (Marker "dependency") #-}

{-# ANN annotatedValue homeMarker #-}
annotatedValue :: Int
annotatedValue = 3
