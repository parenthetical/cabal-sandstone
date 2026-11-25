-- | The builder of a package's skeleton: its source with every Haskell
-- module file emptied. Configuring a unit, preprocessing it and linking
-- it only check that the module files exist, so derivations that take the
-- skeleton instead of the source keep their inputs when a module changes.
module CabalSandstone.PackageSkeleton
  ( packageSkeletonBuilder
  , copySkeleton
  ) where

import Control.Monad (forM_, when)
import System.Directory
import System.Environment (getEnv)
import System.FilePath (takeExtension, (</>))

packageSkeletonBuilder :: IO ()
packageSkeletonBuilder = do
  source <- getEnv "source"
  outputPath <- getEnv "out"
  copySkeleton source outputPath

copySkeleton :: FilePath -> FilePath -> IO ()
copySkeleton source target = do
  createDirectoryIfMissing True target
  entries <- listDirectory source
  forM_ entries $ \entry -> do
    let sourcePath = source </> entry
        targetPath = target </> entry
    isDirectory <- doesDirectoryExist sourcePath
    isFile <- doesFileExist sourcePath
    if isDirectory
      then copySkeleton sourcePath targetPath
      else when isFile $
        if isHaskellModuleFile entry
          then writeFile targetPath ""
          else copyFile sourcePath targetPath

isHaskellModuleFile :: FilePath -> Bool
isHaskellModuleFile file = takeExtension file `elem` [".hs", ".lhs", ".hs-boot", ".lhs-boot", ".hsig", ".lhsig"]
