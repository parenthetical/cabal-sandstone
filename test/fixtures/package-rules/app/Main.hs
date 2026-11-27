module Main (main) where

import Database.PostgreSQL.LibPQ (libpqVersion)
import Graphics.X11.Types (xK_a)
import Graphics.X11.XScreenSaver (compiledWithXScreenSaver)
import Graphics.X11.Xinerama (compiledWithXinerama)
import Network.Protocol.TLS.GNU (DigestAlgorithm (SHA1))

main :: IO ()
main = do
  version <- libpqVersion
  print (version > 0, compiledWithXinerama, compiledWithXScreenSaver, xK_a, fromEnum SHA1)
