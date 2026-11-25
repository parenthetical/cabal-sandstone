-- | Store objects that the project's packages need from outside Haskell
-- and that the pkg-config map doesn't provide: C libraries without a
-- @.pc@ file, and programs.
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
-- libraries: those of the given pkg-config directories, then the
-- system dependencies.
searchPathVariables :: [Text] -> [Text] -> [(Text, Text)]
searchPathVariables pkgConfigDirectories dependencies =
  [ ("PKG_CONFIG_PATH", T.intercalate ":" (pkgConfigDirectories <> directoriesOfDependencies ["/lib/pkgconfig", "/share/pkgconfig"]))
  , ("C_INCLUDE_PATH", T.intercalate ":" (directoriesOfDependencies ["/include"]))
  , ("LIBRARY_PATH", T.intercalate ":" (directoriesOfDependencies ["/lib"]))
  ]
  where
    directoriesOfDependencies subdirectories =
      [dependency <> subdirectory | dependency <- dependencies, subdirectory <- subdirectories]
