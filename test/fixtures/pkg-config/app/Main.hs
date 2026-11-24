{-# LANGUAGE ForeignFunctionInterface #-}
module Main (main) where

import Foreign.C.String (CString, peekCString)

foreign import ccall "zlib.h zlibVersion" zlibVersion :: IO CString

main :: IO ()
main = do
  version <- peekCString =<< zlibVersion
  putStrLn ("linked with zlib " ++ takeWhile (/= '.') version)
