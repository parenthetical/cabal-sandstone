module Cycle.Edge (Edge (..), edgeCount) where

import {-# SOURCE #-} Cycle.Node (Node)

data Edge = Edge Node Node

edgeCount :: [Edge] -> Int
edgeCount = length
