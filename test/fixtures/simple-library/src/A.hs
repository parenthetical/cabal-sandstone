module A (a, Shape (..), total, render) where

import B (b)

a :: Int
a = b + 1

data Shape = Circle Double | Square Double deriving Show

total :: [Shape] -> Double
total = sum . map area
  where
    area (Circle radius) = pi * radius * radius
    area (Square side) = side * side

render :: [Shape] -> String
render shapes = unlines [show index <> ": " <> show shape | (index, shape) <- zip [1 :: Int ..] shapes]
