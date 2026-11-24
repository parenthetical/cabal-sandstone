module Shapes.Area (area) where

import Shapes (Shape (..))

area :: Shape -> Int
area (Square side) = side * side
area (Rectangle width height) = width * height
