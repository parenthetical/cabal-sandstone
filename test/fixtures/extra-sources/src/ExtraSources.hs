{-# LANGUAGE GHCForeignImportPrim, MagicHash, UnboxedTuples, UnliftedFFITypes #-}
module ExtraSources (fromC, fromCxx, fromAssembly, fromCmm) where

import Data.Int (Int64)
import GHC.Exts (Word (W#), Word#)

foreign import ccall unsafe "extra_sources_add" add :: Int64 -> Int64 -> Int64
foreign import ccall unsafe "extra_sources_multiply" multiply :: Int64 -> Int64 -> Int64
foreign import ccall unsafe "extra_sources_answer" answer :: Int64
foreign import prim "extra_sources_increment" increment# :: Word# -> Word#

fromC :: Int64
fromC = add 2 3

fromCxx :: Int64
fromCxx = multiply 6 7

fromAssembly :: Int64
fromAssembly = answer

fromCmm :: Word
fromCmm = case 99 of W# w -> W# (increment# w)
