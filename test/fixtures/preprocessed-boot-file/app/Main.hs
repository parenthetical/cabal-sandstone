module Main (main) where

import Cycle.Edge (Edge (..), edgeCount)
import Cycle.Node (Node (..), nodeSize)

main :: IO ()
main = do
  let leaf = Node "leaf" []
      root = Node "root" [Edge leaf leaf]
      Node _ edges = root
  print (nodeSize, edgeCount edges)
