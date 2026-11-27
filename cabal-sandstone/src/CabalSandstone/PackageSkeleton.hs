-- | The builder of a package's skeleton: its source with every Haskell
-- module file emptied, apart from boot files. Configuring a unit,
-- preprocessing it and linking it only check that the module files exist,
-- so derivations that take the skeleton instead of the source keep their
-- inputs when a module changes.
module CabalSandstone.PackageSkeleton
  ( packageSkeletonBuilder
  , copySkeleton
  ) where

import Control.Monad (forM, forM_, when)
import Data.Set (Set)
import Data.Set qualified as Set
import System.Directory
import System.Environment (getEnv)
import System.FilePath (normalise, takeExtension, (</>))

import Distribution.Client.Utils (tryReadAddSourcePackageDesc)
import Distribution.PackageDescription
  ( PackageDescription (dataDir, dataFiles, extraDocFiles, extraFiles, extraSrcFiles, specVersion)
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
  copySkeleton source outputPath

copySkeleton :: FilePath -> FilePath -> IO ()
copySkeleton source target = do
  keptFiles <- nonModuleFiles source
  let copyDirectory relative = do
        createDirectoryIfMissing True (target </> relative)
        entries <- listDirectory (source </> relative)
        forM_ entries $ \entry -> do
          let relativePath = relative </> entry
          isDirectory <- doesDirectoryExist (source </> relativePath)
          isFile <- doesFileExist (source </> relativePath)
          if isDirectory
            then copyDirectory relativePath
            else when isFile $
              if isEmptiedSourceFile entry && normalise relativePath `Set.notMember` keptFiles
                then writeFile (target </> relativePath) ""
                else copyFile (source </> relativePath) (target </> relativePath)
  copyDirectory ""

-- | Boot files keep their contents: when Cabal configures a unit, it
-- copies the boot file of a preprocessed module, such as an @.hsc@ one,
-- into the build directory, where the compiler reads it.
isEmptiedSourceFile :: FilePath -> Bool
isEmptiedSourceFile file = takeExtension file `elem` [".hs", ".lhs", ".hsig", ".lhsig"]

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
  let matching glob =
        map (normalise . getSymbolicPath)
          <$> matchDirFileGlobWithDie verbosity (\_ _ -> pure []) (specVersion description) workingDirectory glob
      dataDirectory = dataDir description
      inDataDirectory file
        | null (getSymbolicPath dataDirectory) = Path.sameDirectory Path.</> file
        | otherwise = dataDirectory Path.</> file
  dataFilePaths <- forM (dataFiles description) (matching . inDataDirectory)
  otherFilePaths <- forM
    (extraSrcFiles description <> extraDocFiles description <> extraFiles description)
    (matching . Path.relativeSymbolicPath)
  pure (Set.fromList (concat (dataFilePaths <> otherFilePaths)))
