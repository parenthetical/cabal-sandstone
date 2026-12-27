-- | The builder of a package's skeleton: its source without its Haskell
-- modules, apart from boot files, and the list of all of its files.
-- Configuring a unit, preprocessing it and linking it only need to know
-- that a module's file exists, which Cabal finds in the list
-- (@configure --package-files@), so derivations that take the skeleton
-- instead of the source keep their inputs when a module changes.
module CabalSandstone.PackageSkeleton
  ( packageSkeletonBuilder
  , copySkeleton
  ) where

import Control.Monad (forM, unless)
import Data.List qualified as List
import Data.Set (Set)
import Data.Set qualified as Set
import System.Directory
import System.Environment (getEnv)
import System.FilePath (normalise, takeExtension, (</>))

import Distribution.Client.Utils (tryReadAddSourcePackageDesc)
import Distribution.PackageDescription
  ( PackageHeader (..)
  , packageHeader
  )
import Distribution.PackageDescription.Configuration (flattenPackageDescription)
import Distribution.Simple.Glob (matchDirFileGlobWithDie)
import Distribution.Utils.Path (getSymbolicPath, makeSymbolicPath)
import Distribution.Utils.Path qualified as Path
import Distribution.Verbosity (defaultVerbosityHandles, mkVerbosity, silent)

packageSkeletonBuilder :: IO ()
packageSkeletonBuilder = do
  source <- getEnv "source"
  outputPath <- getEnv "out"
  packageFileListPath <- getEnv "package-files"
  copySkeleton source outputPath packageFileListPath

copySkeleton :: FilePath -> FilePath -> FilePath -> IO ()
copySkeleton source target packageFileListPath = do
  keptFiles <- nonModuleFiles source
  let copyDirectory relative = do
        createDirectoryIfMissing True (target </> relative)
        entries <- listDirectory (source </> relative)
        fmap concat $ forM entries $ \entry -> do
          let relativePath = relative </> entry
          isDirectory <- doesDirectoryExist (source </> relativePath)
          isFile <- doesFileExist (source </> relativePath)
          if isDirectory
            then copyDirectory relativePath
            else if not isFile
              then pure []
              else do
                unless (isModuleFile entry && normalise relativePath `Set.notMember` keptFiles) $
                  copyFile (source </> relativePath) (target </> relativePath)
                pure [normalise relativePath]
  packageFiles <- copyDirectory ""
  writeFile packageFileListPath (unlines (List.sort packageFiles))

-- | Boot files stay: when Cabal configures a unit, it copies the boot file
-- of a preprocessed module, such as an @.hsc@ one, into the build
-- directory, where the compiler reads it.
isModuleFile :: FilePath -> Bool
isModuleFile file = takeExtension file `elem` [".hs", ".lhs", ".hsig", ".lhsig"]

-- | Data, extra source, doc and other files, relative to the package
-- directory. They keep their contents even when they end in @.hs@, since
-- Setup copy installs data files (such as happy's templates) and a
-- module can include the others.
nonModuleFiles :: FilePath -> IO (Set FilePath)
nonModuleFiles packageDirectory = do
  let verbosity = mkVerbosity defaultVerbosityHandles silent
      workingDirectory = Just (makeSymbolicPath packageDirectory)
  description <-
    flattenPackageDescription
      <$> tryReadAddSourcePackageDesc verbosity packageDirectory "cannot read the package's cabal file"
  let header = packageHeader description
      matching glob =
        map (normalise . getSymbolicPath)
          <$> matchDirFileGlobWithDie verbosity (\_ _ -> pure []) (specVersion header) workingDirectory glob
      dataDirectory = dataDir header
      inDataDirectory file
        | null (getSymbolicPath dataDirectory) = Path.sameDirectory Path.</> file
        | otherwise = dataDirectory Path.</> file
  dataFilePaths <- forM (dataFiles header) (matching . inDataDirectory)
  otherFilePaths <- forM
    (extraSrcFiles header <> extraDocFiles header <> extraFiles header)
    (matching . Path.relativeSymbolicPath)
  pure (Set.fromList (concat (dataFilePaths <> otherFilePaths)))
