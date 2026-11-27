module Exported () where

import Data.Int (Int64)
import ExtraSources (fromC)

foreign export ccall "extra_sources_from_haskell" fromHaskell :: Int64

fromHaskell :: Int64
fromHaskell = fromC * 10
