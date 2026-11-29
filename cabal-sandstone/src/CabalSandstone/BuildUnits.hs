-- | The cabal fork's @CABAL_BUILD_BACKEND@: builds the units that cabal
-- asks for with the project derivation and links each one's installed
-- files at cabal's path. It also tells cabal which pkg-config modules
-- the pkg-config map has, for planning, and where configuring a unit on
-- the host finds them.
module CabalSandstone.BuildUnits
  ( buildUnitsCommand
  , compilerDescriptionCommand
  , pkgConfigModulesCommand
  , unitEnvironmentCommand
  ) where

import Control.Exception (IOException, try)
import Control.Monad (forM, forM_, mfilter, unless)
import Control.Monad.IO.Class (liftIO)
import Data.Foldable (for_)
import Data.Traversable (for)
import System.Nix.DerivedPath (SingleDerivedPath)
import System.Nix.Store.Remote (addPermRoot)
import Sandstone.StringContext (contextText, textWithoutContext)
import Data.List qualified as List
import Data.Map qualified as Map
import Data.Text qualified as T
import Data.Text.IO qualified as T
import System.Directory (canonicalizePath, createDirectory, createDirectoryIfMissing, getSymbolicLinkTarget)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (ExitFailure), exitWith)
import System.FilePath (dropTrailingPathSeparator, normalise, takeFileName, (</>))
import System.IO (stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcess)

import Data.Binary qualified as Binary
import Data.ByteString.Lazy qualified as LBS
import Distribution.Client.InstallPlan qualified as InstallPlan
import Distribution.Client.ProjectBuilding.BuildBackend (BuildBackendEnvironment (..), BuildBackendPkgConfigModules (..), BuildUnitsRequest (..), UnitEnvironmentRequest (..))
import Distribution.Types.PkgconfigName (mkPkgconfigName)
import Distribution.Utils.Structured (Structured, structuredDecodeOrFailIO, structuredEncode)
import Distribution.Client.ProjectPlanning.Types (ElaboratedConfiguredPackage (..), ElaboratedSharedConfig (..), elabPkgConfigDependencies)
import Distribution.Client.Types (PackageLocation (..))
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Program (ghcProgram, lookupProgram, programPath)

import Sandstone.CompileModules (storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..))

import CabalSandstone.Build (copyFileTo, packageSourceFiles, projectFiles)
import CabalSandstone.CompilerDescription (compilerDescriptionDerivation, requireSupportedCompiler)
import CabalSandstone.Derivations
import CabalSandstone.LibraryMap (LibraryMap, LibraryOutputs (..), readLibraryMap)
import CabalSandstone.PkgConfigMap (PkgConfigMap (..), pkgConfigResolver, readPkgConfigMap, resolvedPkgConfigDirectories)
import CabalSandstone.Project (libraryOutputsFor, packageSourceLines, unitText)
import CabalSandstone.Tools

-- | Print the modules of the pkg-config map, and the map's file, which
-- cabal monitors. The map is a deriving path, so this builds the map, but
-- none of the libraries.
pkgConfigModulesCommand :: IO ()
pkgConfigModulesCommand = do
  maybePkgConfigMap <- builtPkgConfigMap
  LBS.putStr $ structuredEncode $ case maybePkgConfigMap of
    Nothing -> BuildBackendPkgConfigModules [] []
    Just (mapFile, PkgConfigMap{pkgConfigModules}) ->
      BuildBackendPkgConfigModules (map (mkPkgconfigName . T.unpack) (Map.keys pkgConfigModules)) [mapFile]

-- | Print the PATH entries for pkg-config and the programs of the unit's
-- rules, the PKG_CONFIG_PATH and the directories of the unit's
-- extra-libraries with which cabal configures a unit on the host. Links in
-- the request's directory keep them alive.
unitEnvironmentCommand :: IO ()
unitEnvironmentCommand = do
  UnitEnvironmentRequest
    { unitEnvironmentPlan = installPlan
    , unitEnvironmentUnit = requestedUnit
    , unitEnvironmentLinksDirectory = environmentDirectory
    } <- readRequest
  let unitIdText = prettyShow requestedUnit
  unit <- case [unit | InstallPlan.Configured unit <- InstallPlan.toList installPlan, elabUnitId unit == requestedUnit] of
    [unit] -> pure unit
    _ -> fail $ "the plan doesn't have the unit " <> unitIdText
  let moduleNames = map (T.pack . prettyShow . fst) (elabPkgConfigDependencies unit)
  pkgConfigEnvironment <- if null moduleNames then pure mempty else do
    (mapFile, PkgConfigMap{pkgConfigProgram, pkgConfigModules}) <- builtPkgConfigMap >>= \case
      Just built' -> pure built'
      Nothing -> fail $ unitIdText <> " depends on pkg-config modules, and CABAL_SANDSTONE_PKG_CONFIG_MAP isn't set"
    mapStorePath <- either fail pure (storeObjectOf (T.pack mapFile))
    tools <- toolsOfWrapper
    builders <- buildersFromEnvironment wrapperVariable allBuilderKinds
    daemon <- daemonConnection =<< lookupEnv "CABAL_SANDSTONE_DAEMON_SOCKET"
    resolversOrError <- runStoreRpc daemon $ forM moduleNames $ \moduleName ->
      case Map.lookup moduleName pkgConfigModules of
        Nothing -> fail $ "the pkg-config map doesn't have " <> T.unpack moduleName <> ", which " <> unitIdText <> " depends on"
        Just module' -> do
          Right resolver <- insertDerivation declaredStoreOps (pkgConfigResolver builders tools mapStorePath pkgConfigProgram moduleName module')
          pure (moduleName, resolver)
    resolvers <- either (fail . show) pure resolversOrError
    createDirectoryIfMissing True environmentDirectory
    directoryLists <- forM resolvers $ \(moduleName, resolver) ->
      buildLinked (environmentDirectory </> "pkg-config-" <> T.unpack moduleName) (resolvedPkgConfigDirectories resolver)
    pkgConfig <- buildLinked (environmentDirectory </> "pkg-config") pkgConfigProgram
    pkgConfigDirectories <- List.nub . concatMap lines <$> traverse readFile directoryLists
    pure mempty
      { buildBackendProgramDirectories = [pkgConfig </> "bin"]
      , buildBackendVariables = [("PKG_CONFIG_PATH", List.intercalate ":" pkgConfigDirectories)]
      }

  maybeLibraryMap <- builtLibraryMap
  libraryEnvironment <- flip foldMap maybeLibraryMap $ \libraryMap -> do
    let LibraryOutputs{includeOutputs, libraryOutputs, programOutputs} = libraryOutputsFor libraryMap unit
        outputs = List.nub (includeOutputs <> libraryOutputs <> programOutputs)
    createDirectoryIfMissing True environmentDirectory
    builtOutputs <- forM (zip [0 :: Int ..] outputs) $ \(index, output) ->
      (,) output <$> buildLinked (environmentDirectory </> "library-output-" <> show index) output
    pure mempty
      { buildBackendExtraIncludeDirectories = [path </> "include" | (output, path) <- builtOutputs, output `elem` includeOutputs]
      , buildBackendExtraLibDirectories = [path </> "lib" | (output, path) <- builtOutputs, output `elem` libraryOutputs]
      , buildBackendProgramDirectories = [path </> "bin" | (output, path) <- builtOutputs, output `elem` programOutputs]
      }
  LBS.putStr (structuredEncode (pkgConfigEnvironment <> libraryEnvironment))

-- | Build the compiler description of the backend's GHC, with the
-- programs of its system dependencies, make the link point at it, and
-- print its path. cabal plans with that compiler and those programs.
compilerDescriptionCommand :: FilePath -> IO ()
compilerDescriptionCommand link = do
  ghc <- backendGhc
  systemDependencies <- backendSystemDependencies
  tools <- toolsOfWrapper
  builders <- buildersFromEnvironment wrapperVariable allBuilderKinds
  daemon <- daemonConnection =<< lookupEnv "CABAL_SANDSTONE_DAEMON_SOCKET"
  descriptionDerivationOrError <- runStoreRpc daemon $ do
    Right inserted <- insertDerivation declaredStoreOps (compilerDescriptionDerivation builders tools ghc systemDependencies)
    pure inserted
  descriptionDerivation <- either (fail . show) pure descriptionDerivationOrError
  putStrLn =<< buildLinked link (built (opaque descriptionDerivation))

-- | The GHC that the backend builds with, from CABAL_SANDSTONE_GHC.
backendGhc :: IO SingleDerivedPath
backendGhc =
  lookupEnv "CABAL_SANDSTONE_GHC" >>= \case
    Just derivingPath | not (null derivingPath) -> either fail pure (parseDerivingPath (T.pack derivingPath))
    _ -> fail "the build backend needs CABAL_SANDSTONE_GHC, the deriving path of the GHC that it builds with"

-- | The deriving paths in CABAL_SANDSTONE_SYSTEM_DEPENDENCIES.
backendSystemDependencies :: IO [SingleDerivedPath]
backendSystemDependencies =
  traverse (either fail pure . parseDerivingPath . T.pack) . words . maybe "" id
    =<< lookupEnv "CABAL_SANDSTONE_SYSTEM_DEPENDENCIES"

-- | The library-name map that CABAL_SANDSTONE_LIBRARY_MAP names, built.
builtLibraryMap :: IO (Maybe LibraryMap)
builtLibraryMap = do
  libraryMap <-
    traverse (either fail pure . parseDerivingPath . T.pack) . mfilter (not . null)
      =<< lookupEnv "CABAL_SANDSTONE_LIBRARY_MAP"
  for libraryMap $ \derivingPath ->
    readLibraryMap =<< buildPrinted ["--no-link"] derivingPath

-- | The pkg-config map that CABAL_SANDSTONE_PKG_CONFIG_MAP names, built.
-- It is a deriving path; building it builds none of the libraries.
builtPkgConfigMap :: IO (Maybe (FilePath, PkgConfigMap))
builtPkgConfigMap = do
  pkgConfigMap <-
    traverse (either fail pure . parseDerivingPath . T.pack) . mfilter (not . null)
      =<< lookupEnv "CABAL_SANDSTONE_PKG_CONFIG_MAP"
  for pkgConfigMap $ \derivingPath -> do
    mapFile <- buildPrinted ["--no-link"] derivingPath
    (,) mapFile <$> readPkgConfigMap mapFile

-- | Build a deriving path with a link that keeps its output.
buildLinked :: FilePath -> SingleDerivedPath -> IO FilePath
buildLinked link = buildPrinted ["--out-link", link]

buildPrinted :: [String] -> SingleDerivedPath -> IO FilePath
buildPrinted linkArguments derivingPath = do
  storeArguments <- maybe [] (\store -> ["--store", store]) <$> lookupEnv "CABAL_SANDSTONE_STORE"
  printedOutPaths <- readProcess "nix" (
    ["--extra-experimental-features", "nix-command ca-derivations dynamic-derivations"]
      <> storeArguments
      <> ["build"] <> linkArguments <> ["--print-out-paths", T.unpack (renderDerivingPath derivingPath)]) ""
  case lines printedOutPaths of
    [path] -> pure path
    _ -> fail $ "nix build didn't print one path for " <> T.unpack (renderDerivingPath derivingPath) <> ": " <> printedOutPaths

buildUnitsCommand :: IO ()
buildUnitsCommand = do
  BuildUnitsRequest
    { buildUnitsPlan = installPlan
    , buildUnitsSharedConfig = sharedConfig
    , buildUnitsInstalledFilesLinks = requests
    } <- readRequest
  requireSupportedCompiler (pkgConfigCompiler sharedConfig)
  tools <- toolsOfWrapper
  builders <- buildersFromEnvironment wrapperVariable allBuilderKinds
  daemon <- daemonConnection =<< lookupEnv "CABAL_SANDSTONE_DAEMON_SOCKET"
  storeArguments <- maybe [] (\store -> ["--store", store]) <$> lookupEnv "CABAL_SANDSTONE_STORE"
  backendGhcDerivingPath <- backendGhc
  systemDependencies <- backendSystemDependencies
  pkgConfigMap <-
    traverse (either fail pure . parseDerivingPath . T.pack) . mfilter (not . null)
      =<< lookupEnv "CABAL_SANDSTONE_PKG_CONFIG_MAP"
  libraryMap <-
    traverse (either fail pure . parseDerivingPath . T.pack) . mfilter (not . null)
      =<< lookupEnv "CABAL_SANDSTONE_LIBRARY_MAP"

  -- The derivations run the compiler from the backend's compiler
  -- description, which cabal planned with.
  compilerPath <- case lookupProgram ghcProgram (pkgConfigCompilerProgs sharedConfig) of
    Just configured -> canonicalizePath (programPath configured)
    Nothing -> fail "cabal's plan doesn't name ghc"
  ghc <- either (\_ -> fail $ "the compiler is not in the Nix store: " <> compilerPath) (pure . opaque) $
    storeObjectOf (T.pack compilerPath)

  let plannedUnits =
        [ unit
        | planUnit <- InstallPlan.toList installPlan
        , unit <- case planUnit of
            InstallPlan.Configured unit -> [unit]
            InstallPlan.Installed unit -> [unit]
            InstallPlan.PreExisting _ -> []
        ]
      sourceLocations = [(elabPkgSourceId unit, elabPkgSourceLocation unit) | unit <- plannedUnits]
      -- Every unit's configure gets the programs that cabal found, ld and
      -- strip on PATH among them. The project builder can only write
      -- derivations that name a store object in the closure of its inputs.
      programStoreObjects = List.nub
        [ opaque storeObject
        | unit <- plannedUnits
        , plannedProgramPath <- Map.elems (elabProgramPaths unit)
        , Right storeObject <- [storeObjectOf (T.pack plannedProgramPath)]
        ]
      packageDirectories = List.nub
        [ (dropTrailingPathSeparator (normalise directory), sourcePackage)
        | (sourcePackage, LocalUnpackedPackage directory) <- sourceLocations
        ]
      -- The sdist tarballs that cabal writes for source-repository-packages.
      repositoryTarballs = List.nub
        [normalise tarball | (_, RemoteSourceRepoPackage _ (Just tarball)) <- sourceLocations]

  projectDerivation <- withSystemTempDirectory "cabal-sandstone" $ \temporaryDirectory -> do
    let planFile = temporaryDirectory </> "cabal-plan"
    LBS.writeFile planFile (Binary.encode (installPlan, sharedConfig))
    sourceCopies <- forM (zip [0 :: Int ..] packageDirectories) $ \(index, (directory, sourcePackage)) -> do
      let sourceCopy = temporaryDirectory </> ("source-" <> show index)
      createDirectory sourceCopy
      files <- projectFiles directory
      sourceFiles <- packageSourceFiles directory files "."
      forM_ sourceFiles $ copyFileTo directory sourceCopy
      pure (directory, sourcePackage, sourceCopy)

    projectDerivationOrError <- runStoreRpc daemon $ do
      let insert path name = do
            Right inserted <- insertFileFromPath declaredStoreOps path name
            pure inserted
          insertBuilder derivation = do
            Right inserted <- insertDerivation declaredStoreOps derivation
            pure inserted

      plan <- insert planFile "cabal-plan"
      liftIO $ T.hPutStrLn stderr $ "cabal's plan is in " <> contextText (renderStorePath plan)
      -- Named after the package, since a package at the project root
      -- doesn't have a directory name of its own.
      directorySources <- forM sourceCopies $ \(directory, sourcePackage, sourceCopy) ->
        (,) directory <$> insert sourceCopy (storeNameify (T.pack ("source-" <> prettyShow sourcePackage)))
      tarballSources <- forM repositoryTarballs $ \tarball ->
        (,) tarball <$> insert tarball (storeNameify (T.pack (takeFileName tarball)))
      let sources = directorySources <> tarballSources

      -- The same derivation as cabal planned with.
      compilerDescription <- insertBuilder $ compilerDescriptionDerivation builders tools backendGhcDerivingPath systemDependencies
      let compilerDescriptionOutput = built (opaque compilerDescription)

      insertBuilder $
        builderDerivation builders tools "project.drv" (DerivationOutput []) ProjectBuilder
          [ ("plan", renderStorePath plan)
          , ("compilerDescription", rendered compilerDescriptionOutput)
          , ("projectDescription", "")
          , ("packageSources", packageSourceLines sources)
          , ("ghc", rendered ghc)
          , ("pkgConfigMap", maybe "" rendered pkgConfigMap)
          , ("libraryMap", maybe "" rendered libraryMap)
          , ("systemDependencies", argumentLines (map rendered systemDependencies))
          , ("units", argumentLines [textWithoutContext (T.pack (prettyShow requestedUnit)) | (requestedUnit, _) <- requests])
          -- The plan names these, and the builder writes derivations that
          -- run them.
          , ("programs", argumentLines (map rendered programStoreObjects))
          ]
    either (fail . show) pure projectDerivationOrError

  let installable = contextText (renderStorePath projectDerivation) <> "^out^out"
  -- A caller can build the derivations of many projects in one nix build,
  -- which runs their units in parallel. The exit code stops cabal from
  -- looking for the units, which aren't built.
  lookupEnv "CABAL_SANDSTONE_PROJECT_DERIVATION_FILE" >>= \case
    Just projectDerivationFile | not (null projectDerivationFile) -> do
      T.writeFile projectDerivationFile installable
      T.hPutStrLn stderr $ "wrote " <> installable <> " to " <> T.pack projectDerivationFile <> " without building it"
      exitWith (ExitFailure 1)
    _ -> pure ()
  for_ requests $ \(requestedUnit, _) -> T.hPutStrLn stderr $ "building unit " <> T.pack (prettyShow requestedUnit)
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

    -- Each link becomes an indirect garbage collector root, which lasts
    -- as long as the link points at the unit.
    rootsOrError <- runStoreRpc daemon $
      forM_ requests $ \(requestedUnit, installedFilesLink) -> do
        installedFiles <- liftIO $ getSymbolicLinkTarget (unitLinks </> T.unpack (unitText requestedUnit))
        currentLinkTarget <- liftIO $ try (getSymbolicLinkTarget installedFilesLink)
        unless (either (const False) (== installedFiles) (currentLinkTarget :: Either IOException FilePath)) $ do
          installedFilesPath <- either fail pure (parseStorePath (T.pack installedFiles))
          _root <- addPermRoot installedFilesPath installedFilesLink
          pure ()
    either (fail . show) pure rootsOrError

-- | The request that cabal writes to the standard input.
readRequest :: (Binary.Binary request, Structured request) => IO request
readRequest =
  LBS.getContents >>= structuredDecodeOrFailIO >>= either
    (\problem -> fail $ "cannot read cabal's request, which happens when cabal and the backend are built from different versions of cabal's types: " <> problem)
    pure

-- | The programs that the wrapper names in @CABAL_SANDSTONE_BASH@ and the
-- like.
toolsOfWrapper :: IO Tools
toolsOfWrapper = toolsFromEnvironment wrapperVariable
