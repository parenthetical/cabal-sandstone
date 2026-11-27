{-# LANGUAGE CApiFFI #-}
-- | The capi import makes ghc compile a C stub that includes sodium.h.
module SodiumVersion (sodiumVersion, sodiumLabel) where

import Foreign.C.String (CString, peekCString)

foreign import capi "sodium.h sodium_version_string" sodiumVersionString :: IO CString

sodiumVersion :: IO String
sodiumVersion = peekCString =<< sodiumVersionString

-- | Not inlined, so an edit of the text changes the library's objects
-- and not its interface.
sodiumLabel :: String
sodiumLabel = "libsodium"
{-# NOINLINE sodiumLabel #-}
