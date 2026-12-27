-- | The executable names of a GHC installation. A cross compiler uses
-- its target prefix on GHC and its companion programs.
module CabalSandstone.CompilerPrograms
  ( CompilerPrograms (..)
  , findCompilerPrograms
  , compilerProgram
  ) where

import Control.Monad (unless)
import Data.List qualified as List
import System.Directory (doesFileExist, listDirectory)
import System.FilePath (takeDirectory, (</>))

data CompilerPrograms = CompilerPrograms
  { compilerGhc :: FilePath
  , compilerGhcPkg :: FilePath
  , compilerGhcName :: FilePath
  , compilerPrefix :: FilePath
  } deriving (Eq, Show)

-- | Find an installation's unversioned GHC and its matching ghc-pkg. A
-- compiler environment can also contain unprefixed tools, so a single
-- target-prefixed GHC takes precedence over @bin/ghc@.
findCompilerPrograms :: FilePath -> IO CompilerPrograms
findCompilerPrograms ghc = do
  let bin = ghc </> "bin"
  entries <- listDirectory bin
  ghcName <- case List.sort [entry | entry <- entries, "-ghc" `List.isSuffixOf` entry] of
    [crossGhc] -> pure crossGhc
    [] | "ghc" `elem` entries -> pure "ghc"
       | otherwise -> fail $ "no unversioned GHC executable in " <> bin
    crossGhcs -> fail $ "multiple target-prefixed GHC executables in " <> bin <> ": " <> List.intercalate ", " crossGhcs
  let prefix = take (length ghcName - 3) ghcName
      programs = CompilerPrograms
        { compilerGhc = bin </> ghcName
        , compilerGhcPkg = bin </> prefix <> "ghc-pkg"
        , compilerGhcName = ghcName
        , compilerPrefix = prefix
        }
  ghcExists <- doesFileExist (compilerGhc programs)
  unless ghcExists $ fail $ "GHC executable does not exist: " <> compilerGhc programs
  ghcPkgExists <- doesFileExist (compilerGhcPkg programs)
  unless ghcPkgExists $ fail $ "the package database tool of " <> compilerGhc programs <> " does not exist: " <> compilerGhcPkg programs
  pure programs

-- | A companion program with the same target prefix as GHC.
compilerProgram :: CompilerPrograms -> FilePath -> FilePath
compilerProgram programs name =
  takeDirectory (compilerGhc programs) </> compilerPrefix programs <> name
