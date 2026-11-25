{-# LANGUAGE CApiFFI #-}
module Main (main) where

import Foreign.C.String (CString, peekCString)
import Foreign.C.Types (CSize (..))

-- The C wrapper that ghc compiles for a capi import includes the header,
-- which includes glib's headers.
foreign import capi "glib-object.h g_type_name" gTypeName :: CSize -> IO CString

-- G_TYPE_INT, the sixth fundamental type.
typeInt :: CSize
typeInt = 6 * 4

main :: IO ()
main = putStrLn =<< peekCString =<< gTypeName typeInt
