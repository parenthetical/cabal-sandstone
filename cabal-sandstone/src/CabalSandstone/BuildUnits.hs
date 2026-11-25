-- | The cabal fork's @CABAL_BUILD_BACKEND@: builds the units that cabal
-- asks for with the project derivation and links each one's installed
-- files at cabal's path. It also tells cabal which pkg-config modules
-- the pkg-config map has, for planning.
module CabalSandstone.BuildUnits
  ( buildUnitsCommand
  , pkgConfigModulesCommand
  ) where

import Control.Exception (IOException, try)
import Control.Monad (forM, forM_, mfilter, unless)
import Data.Foldable (for_)
import Data.List qualified as List
import Data.Map qualified as Map
import Data.Text qualified as T
import Data.Text.IO qualified as T
import System.Directory (canonicalizePath, createDirectory, getSymbolicLinkTarget)
import System.Environment (lookupEnv)
import System.FilePath (dropTrailingPathSeparator, normalise, takeFileName, (</>))
import System.IO (stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcess)

import Distribution.Client.InstallPlan qualified as InstallPlan
import Distribution.Client.ProjectPlanning.Types (ElaboratedConfiguredPackage (..), ElaboratedSharedConfig (..))
import Distribution.Client.Types (PackageLocation (..))
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Program (ghcProgram, lookupProgram, programPath)
import Distribution.Types.UnitId (UnitId, mkUnitId)

import Sandstone.CompileModules (storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..))

import CabalSandstone.Build (copyFileTo, packageSourceFiles, projectFiles)
import CabalSandstone.Derivations
import CabalSandstone.PkgConfigMap (PkgConfigMap (..), readPkgConfigMap)
import CabalSandstone.Project (packageSourceLines, unitText)
import CabalSandstone.ProjectPlan
import CabalSandstone.Tools

-- | A unit that cabal asks for, and the path that cabal reads its
-- installed files from.
data UnitRequest = UnitRequest
  { requestedUnit :: UnitId
  , installedFilesLink :: FilePath
  }

parseUnitRequests :: String -> Either String [UnitRequest]
parseUnitRequests = traverse parseLine . filter (not . null) . lines
  where
    parseLine line = case break (== '\t') line of
      (unitId, '\t' : link) -> Right (UnitRequest (mkUnitId unitId) link)
      _ -> Left $ "not a unit and a path: " <> line

-- | Print a line @module NAME@ for each module of the pkg-config map,
-- and a line @file PATH@ with the map's file, which cabal monitors. The
-- map is a deriving path, so this builds the map, but none of the
-- libraries.
pkgConfigModulesCommand :: IO ()
pkgConfigModulesCommand = do
  storeArguments <- maybe [] (\store -> ["--store", store]) <$> lookupEnv "CABAL_SANDSTONE_STORE"
  pkgConfigMap <-
    traverse (either fail pure . parseDerivingPath . T.pack) . mfilter (not . null)
      =<< lookupEnv "CABAL_SANDSTONE_PKG_CONFIG_MAP"
  for_ pkgConfigMap $ \derivingPath -> do
    printedOutPaths <- readProcess "nix" (
      ["--extra-experimental-features", "nix-command ca-derivations dynamic-derivations"]
        <> storeArguments
        <> ["build", "--no-link", "--print-out-paths", T.unpack (renderDerivingPath derivingPath)]) ""
    mapFile <- case lines printedOutPaths of
      [path] -> pure path
      _ -> fail $ "nix build didn't print one path for the pkg-config map: " <> printedOutPaths
    PkgConfigMap{pkgConfigModules} <- readPkgConfigMap mapFile
    putStr $ unlines $ ("file " <> mapFile) : ["module " <> T.unpack name | name <- Map.keys pkgConfigModules]

buildUnitsCommand :: FilePath -> FilePath -> IO ()
buildUnitsCommand planFile unitsFile = do
  ProjectPlan{installPlan, sharedConfig} <- readProjectPlan planFile
  requests <- either fail pure . parseUnitRequests =<< readFile unitsFile
  tools <- toolsFromEnvironment $ \name -> "CABAL_SANDSTONE_" <> map toUpperAscii name
  program <- builderProgramFromExecutable
  daemonSocket <- maybe "/nix/var/nix/daemon-socket/socket" id <$> lookupEnv "CABAL_SANDSTONE_DAEMON_SOCKET"
  storeArguments <- maybe [] (\store -> ["--store", store]) <$> lookupEnv "CABAL_SANDSTONE_STORE"
  systemDependencies <-
    traverse (either fail pure . parseDerivingPath . T.pack) . words . maybe "" id
      =<< lookupEnv "CABAL_SANDSTONE_SYSTEM_DEPENDENCIES"
  pkgConfigMap <-
    traverse (either fail pure . parseDerivingPath . T.pack) . mfilter (not . null)
      =<< lookupEnv "CABAL_SANDSTONE_PKG_CONFIG_MAP"

  -- The derivations run the compiler that cabal planned with, so it has
  -- to be in the store.
  compilerPath <- case lookupProgram ghcProgram (pkgConfigCompilerProgs sharedConfig) of
    Just configured -> canonicalizePath (programPath configured)
    Nothing -> fail "cabal's plan doesn't name ghc"
  ghc <- either (\_ -> fail $ "the compiler is not in the Nix store: " <> compilerPath) (pure . opaque) $
    storeObjectOf (T.pack compilerPath)

  let sourceLocations =
        [ elabPkgSourceLocation unit
        | planUnit <- InstallPlan.toList installPlan
        , unit <- case planUnit of
            InstallPlan.Configured unit -> [unit]
            InstallPlan.Installed unit -> [unit]
            InstallPlan.PreExisting _ -> []
        ]
      packageDirectories = List.nub
        [dropTrailingPathSeparator (normalise directory) | LocalUnpackedPackage directory <- sourceLocations]
      -- The sdist tarballs that cabal writes for source-repository-packages.
      repositoryTarballs = List.nub
        [normalise tarball | RemoteSourceRepoPackage _ (Just tarball) <- sourceLocations]

  projectDerivation <- withSystemTempDirectory "cabal-sandstone" $ \temporaryDirectory -> do
    sourceCopies <- forM (zip [0 :: Int ..] packageDirectories) $ \(index, directory) -> do
      let sourceCopy = temporaryDirectory </> ("source-" <> show index)
      createDirectory sourceCopy
      files <- projectFiles directory
      sourceFiles <- packageSourceFiles directory files "."
      forM_ sourceFiles $ copyFileTo directory sourceCopy
      pure (directory, sourceCopy)

    projectDerivationOrError <- runStoreRpc daemonSocket $ do
      let insert path name = do
            Right inserted <- insertFileFromPath declaredStoreOps path name
            pure inserted
          insertBuilder derivation = do
            Right inserted <- insertDerivation declaredStoreOps derivation
            pure inserted

      plan <- insert planFile "cabal-plan"
      directorySources <- forM sourceCopies $ \(directory, sourceCopy) ->
        (,) directory <$> insert sourceCopy (storeNameify (T.pack ("source-" <> takeFileName directory)))
      tarballSources <- forM repositoryTarballs $ \tarball ->
        (,) tarball <$> insert tarball (storeNameify (T.pack (takeFileName tarball)))
      let sources = directorySources <> tarballSources

      compilerDescription <- insertBuilder $
        builderDerivation program tools "compiler-description" ValueOutput ["builder", "compiler-description"]
          (ghc : systemDependencies)
          [ ("ghc", rendered ghc)
          , ("systemDependencies", argumentLines (map rendered systemDependencies))
          ]
      let compilerDescriptionOutput = built (opaque compilerDescription)

      insertBuilder $
        builderDerivation program tools "project.drv" (DerivationOutput []) ["builder", "project"]
          ([opaque plan, compilerDescriptionOutput, ghc] <> map (opaque . snd) sources <> maybe [] pure pkgConfigMap <> systemDependencies)
          [ ("plan", renderStorePath plan)
          , ("compilerDescription", rendered compilerDescriptionOutput)
          , ("projectDescription", "")
          , ("packageSources", packageSourceLines sources)
          , ("ghc", rendered ghc)
          , ("pkgConfigMap", maybe "" rendered pkgConfigMap)
          , ("systemDependencies", argumentLines (map rendered systemDependencies))
          , ("units", argumentLines [T.pack (prettyShow (requestedUnit request)) | request <- requests])
          ]
    either (fail . show) pure projectDerivationOrError

  let installable = renderStorePath projectDerivation <> "^out^out"
  T.hPutStrLn stderr $ "building " <> installable
  -- The result link keeps the units until they are linked.
  withSystemTempDirectory "cabal-sandstone-result" $ \resultDirectory -> do
    printedOutPaths <- readProcess "nix" (
      ["--extra-experimental-features", "nix-command ca-derivations dynamic-derivations"]
        <> storeArguments
        <> ["build", "-L", "--out-link", resultDirectory </> "result", "--print-out-paths", T.unpack installable]) ""
    unitLinks <- case lines printedOutPaths of
      [path] -> pure path
      _ -> fail $ "nix build printed more than one path: " <> printedOutPaths

    -- nix-store makes the link an indirect garbage collector root, which
    -- lasts as long as the link points at the unit.
    forM_ requests $ \UnitRequest{requestedUnit, installedFilesLink} -> do
      installedFiles <- getSymbolicLinkTarget (unitLinks </> T.unpack (unitText requestedUnit))
      currentLinkTarget <- try (getSymbolicLinkTarget installedFilesLink)
      unless (either (const False) (== installedFiles) (currentLinkTarget :: Either IOException FilePath)) $ do
        _printedLink <- readProcess "nix-store" (storeArguments <> ["--realise", installedFiles, "--add-root", installedFilesLink]) ""
        pure ()
  where
    toUpperAscii character
      | character >= 'a' && character <= 'z' = toEnum (fromEnum character - 32)
      | otherwise = character
