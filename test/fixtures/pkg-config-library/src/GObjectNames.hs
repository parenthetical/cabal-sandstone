{-# LANGUAGE CApiFFI #-}
module GObjectNames (typeName) where

import Foreign.C.String (CString, peekCString)
import Foreign.C.Types (CSize (..))

foreign import capi "glib-object.h g_type_name" gTypeName :: CSize -> IO CString

typeName :: CSize -> IO String
typeName gtype = peekCString =<< gTypeName gtype
