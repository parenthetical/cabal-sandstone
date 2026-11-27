{-# LANGUAGE CApiFFI #-}
-- | The capi import makes ghc compile a C stub that includes sodium.h.
module SodiumVersion (sodiumVersion) where

import Foreign.C.String (CString, peekCString)

foreign import capi "sodium.h sodium_version_string" sodiumVersionString :: IO CString

sodiumVersion :: IO String
sodiumVersion = peekCString =<< sodiumVersionString
