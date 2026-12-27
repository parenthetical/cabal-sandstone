-- | The builder of a package database derivation: one package database
-- with the entries of a set of units. Cabal reads each package database
-- with a @ghc-pkg@ process of its own, so a unit gets one database for
-- all of its dependencies instead of one per dependency.
module CabalSandstone.PackageDatabase
  ( packageDatabaseBuilder
  , packageDatabaseEnvironment
  ) where

import Control.Monad (forM_, when)
import Data.Text (Text)
import Data.Text qualified as T
import Distribution.Simple.Compiler (PackageDBX (SpecificPackageDB))
import Distribution.Simple.Program.HcPkg qualified as HcPkg
import Distribution.Simple.Program.Types (ProgramLocation (FoundOnSystem), simpleConfiguredProgram)
import Distribution.Utils.Path (makeSymbolicPath)
import System.Directory (createDirectory, createFileLink, doesPathExist, listDirectory)
import System.Environment (getEnv)
import System.FilePath (takeExtension, (</>))
import Sandstone.StringContext (ContextText)

import CabalSandstone.CompilerDescription (builderVerbosity)
import CabalSandstone.CompilerPrograms (compilerGhcPkg, findCompilerPrograms)
import CabalSandstone.Derivations (argumentLines, fromArgumentLines)

-- | An entry that names @${pkgroot}@ resolves it against the database's
-- directory, not the directory it's linked from.
packageDatabaseEnvironment :: ContextText -> [ContextText] -> [(Text, ContextText)]
packageDatabaseEnvironment ghc entryDirectories =
  [ ("ghc", ghc)
  , ("entryDirectories", argumentLines entryDirectories)
  ]

-- | Link the entries of the given directories into the output and write
-- its cache.
packageDatabaseBuilder :: IO ()
packageDatabaseBuilder = do
  ghc <- getEnv "ghc"
  entryDirectories <- map T.unpack . fromArgumentLines . T.pack <$> getEnv "entryDirectories"
  outputPath <- getEnv "out"
  createDirectory outputPath
  forM_ entryDirectories $ \directory -> do
    entries <- filter ((== ".conf") . takeExtension) <$> listDirectory directory
    forM_ entries $ \entry -> do
      let link = outputPath </> entry
      linkedAlready <- doesPathExist link
      when linkedAlready $
        fail $ "two of the package databases' directories have the entry " <> entry <> ", the second is " <> directory
      createFileLink (directory </> entry) link
  compilerPrograms <- findCompilerPrograms ghc
  let ghcPkg = simpleConfiguredProgram "ghc-pkg" (FoundOnSystem (compilerGhcPkg compilerPrograms))
  HcPkg.recache ghcPkg builderVerbosity Nothing (SpecificPackageDB (makeSymbolicPath outputPath))
