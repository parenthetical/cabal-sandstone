{-# LANGUAGE CApiFFI #-}
module Main (main) where

import Control.Monad (unless)
import Foreign.C.String (CString, peekCString)
import System.Exit (exitFailure)

foreign import capi "sodium.h sodium_version_string" sodiumVersionString :: IO CString

main :: IO ()
main = do
  version <- peekCString =<< sodiumVersionString
  unless (takeWhile (/= '.') version == "1") exitFailure
