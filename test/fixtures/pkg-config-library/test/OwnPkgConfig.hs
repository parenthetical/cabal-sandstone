{-# LANGUAGE CApiFFI #-}
module Main (main) where

import Foreign.C.String (CString, peekCString)
import Foreign.C.Types (CSize (..))
import System.Exit (exitFailure)

foreign import capi "glib-object.h g_type_name" gTypeName :: CSize -> IO CString

main :: IO ()
main = do
  name <- peekCString =<< gTypeName 24
  if name == "gint" then putStrLn "own pkg-config: gint" else exitFailure
