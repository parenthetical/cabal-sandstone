-- | A module that hsc2hs preprocesses, with a boot file next to it, which
-- Cabal copies into the build directory.
module Cycle.Node (Node (..), nodeSize) where

#include <stdint.h>

import Cycle.Edge (Edge)

data Node = Node String [Edge]

nodeSize :: Int
nodeSize = #{size int32_t}
