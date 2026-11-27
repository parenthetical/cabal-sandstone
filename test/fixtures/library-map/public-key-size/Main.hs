{-# LANGUAGE CApiFFI #-}
-- | The capi import makes ghc compile a C stub that includes sodium.h,
-- whose directory comes from sodium-version's planned registration.
module Main (main) where

import Foreign.C.Types (CSize (..))
import SodiumVersion (sodiumLabel)

foreign import capi "sodium.h value crypto_box_PUBLICKEYBYTES" publicKeyBytes :: CSize

main :: IO ()
main = putStrLn (sodiumLabel ++ " public keys have " ++ show publicKeyBytes ++ " bytes")
