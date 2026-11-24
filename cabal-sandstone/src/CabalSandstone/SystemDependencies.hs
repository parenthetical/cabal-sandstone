-- | Store objects that the project's packages need from outside
-- Haskell: C libraries with their headers and @.pc@ files, and programs
-- such as @pkg-config@ itself.
module CabalSandstone.SystemDependencies
  ( searchPathVariables
  , programDirectories
  ) where

import Data.Text (Text)
import Data.Text qualified as T

-- | The @bin@ directories, for @PATH@.
programDirectories :: [Text] -> [Text]
programDirectories = map (<> "/bin")

-- | The variables that make @pkg-config@ and the C compiler find the
-- libraries.
searchPathVariables :: [Text] -> [(Text, Text)]
searchPathVariables dependencies =
  [ ("PKG_CONFIG_PATH", searchPath ["/lib/pkgconfig", "/share/pkgconfig"])
  , ("C_INCLUDE_PATH", searchPath ["/include"])
  , ("LIBRARY_PATH", searchPath ["/lib"])
  ]
  where
    searchPath subdirectories =
      T.intercalate ":" [dependency <> subdirectory | dependency <- dependencies, subdirectory <- subdirectories]
