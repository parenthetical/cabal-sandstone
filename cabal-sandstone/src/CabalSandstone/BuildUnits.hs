-- | The cabal fork's @CABAL_BUILD_BACKEND@: builds the units that cabal
-- asks for with the project derivation and links each one's installed
-- files at cabal's path. It also tells cabal which pkg-config modules
-- the pkg-config map has, for planning, and where configuring a unit on
-- the host finds them.
module CabalSandstone.BuildUnits
  ( buildUnitsCommand
  , compilerDescriptionCommand
  , installExecutableCommand
  , packageDatabaseCommand
  , pkgConfigModulesCommand
  , unitEnvironmentCommand
  ) where

import Control.Exception (catch)
import Control.Monad (filterM, forM, forM_, mfilter, unless)
import Control.Monad.IO.Class (liftIO)
import Data.Traversable (for)
import System.Nix.DerivedPath (SingleDerivedPath)
import Sandstone.StringContext (contextText, textWithoutContext)
import Data.List qualified as List
import Data.Map qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as T
import System.Directory (canonicalizePath, copyFile, createDirectoryIfMissing, createFileLink, doesPathExist, getSymbolicLinkTarget, listDirectory, makeAbsolute, removeFile, removePathForcibly)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (ExitFailure), exitWith)
import System.FilePath (dropTrailingPathSeparator, isAbsolute, normalise, takeDirectory, takeExtension, takeFileName, (</>))
import System.IO (stderr)
import System.IO.Error (isDoesNotExistError)
import System.Nix.Store.Remote (StoreConnection, addPermRoot)
import System.Posix.Process (getParentProcessID)
import System.Posix.Signals (nullSignal, signalProcess)
import System.Posix.Types (ProcessID)
import Text.Read (readMaybe)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcess)

import Data.Binary qualified as Binary
import Data.ByteString.Lazy qualified as LBS
import Distribution.Client.InstallPlan qualified as InstallPlan
import Distribution.Client.ProjectBuilding.BuildBackend (BuildBackendEnvironment (..), BuildBackendPkgConfigModules (..), BuildBackendPurpose (..), BuildUnitsAnswer (..), BuildUnitsRequest (..), InstallExecutableRequest (..), PackageDatabaseAnswer (..), PackageDatabaseRequest (..), UnitEnvironmentRequest (..))
import Distribution.Client.Types.InstallMethod (InstallMethod (..))
import Distribution.Compat.Graph qualified as Graph
import Distribution.Types.PkgconfigName (mkPkgconfigName)
import Distribution.Utils.Structured (Structured, structuredDecodeOrFailIO, structuredEncode)
import Distribution.Client.ProjectPlanning.Types (ElaboratedComponent (..), ElaboratedConfiguredPackage (..), ElaboratedInstallPlan, ElaboratedPackageOrComponent (..), ElaboratedSharedConfig (..))
import Distribution.Package (UnitId, installedUnitId, packageName)
import Distribution.Client.Types (PackageLocation (..))
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Program (ghcProgram, lookupProgram, programPath)
import Distribution.Simple.Program.Db (configuredPrograms)
import Distribution.Simple.GHC.ReplCall (readReplCall)

import Sandstone.CompileModules (storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..))

import CabalSandstone.Build (packageSourceFiles, projectFiles)
import CabalSandstone.BuildSpec (BuildPlan (..), BuildSpec (..), buildSpecUnitId, buildsLibrary, makeBuildPlan, pkgConfigModulesOf)
import CabalSandstone.BuildOutput (NixBuildResult (..), OutputStyle (..), PlanUnit (..), outputStyleFromEnvironment, runNixBuild)
import CabalSandstone.CompilerDescription (compilerDescriptionDerivation, requireSupportedCompiler)
import CabalSandstone.Derivations
import CabalSandstone.GeneratedDerivations (rebuildGeneratedDerivations)
import CabalSandstone.LibraryMap (LibraryMap, LibraryOutputs (..), readLibraryMap)
import CabalSandstone.PackageDatabase (packageDatabaseEnvironment)
import CabalSandstone.PkgConfigMap (PkgConfigMap (..), pkgConfigResolver, readPkgConfigMap, resolvedPkgConfigDirectories)
import CabalSandstone.ExtraSourceObjects (readExtraSourceObjects)
import CabalSandstone.InstallUnit (haddockDirectory)
import CabalSandstone.SourceFiles (LocalPackageSource (..), insertSourceFiles, packageSourcesEnvironment)
import CabalSandstone.Project (libraryOutputsFor, replCallLink, replConfiguredLink, replExtraSourceObjectsLink, unitText)
import CabalSandstone.Tools

-- | Keep an installed executable's store object alive. A symlink is its own
-- root. A copied executable has a root beside it because the copy can't link
-- to the store.
installExecutableCommand :: IO ()
installExecutableCommand = do
  InstallExecutableRequest
    { installExecutableSource = requestedSource
    , installExecutableDestination = requestedDestination
    , installExecutableMethod = installMethod
    } <- readRequest
  source <- canonicalizePath requestedSource
  destination <- makeAbsolute requestedDestination
  let rootLink = case installMethod of
        InstallMethodSymlink -> destination
        InstallMethodCopy -> takeDirectory destination </> ".cabal-sandstone" </> takeFileName destination
  createDirectoryIfMissing True (takeDirectory rootLink)
  case installMethod of
    InstallMethodSymlink -> pure ()
    InstallMethodCopy -> removePathForcibly rootLink
  _ <- readProcess "nix-store" ["--realise", source, "--add-root", rootLink] ""
  case installMethod of
    InstallMethodSymlink -> do
      -- nix-store links the whole store object. Point its root at the
      -- executable instead; the indirect root follows the new link.
      removeFile destination
      createFileLink source destination
    InstallMethodCopy -> pure ()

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

-- | Print the unit's configuration and the environment for its host targets:
-- PATH entries for pkg-config and the programs of the unit's rules,
-- PKG_CONFIG_PATH, the directories of its extra-libraries and its dependency
-- package database. Links in the request's directory keep them alive.
unitEnvironmentCommand :: IO ()
unitEnvironmentCommand = do
  UnitEnvironmentRequest
    { unitEnvironmentComponentPlan = componentPlan
    , unitEnvironmentPlan = installPlan
    , unitEnvironmentSharedConfig = sharedConfig
    , unitEnvironmentResult = buildResult
    , unitEnvironmentUnit = requestedUnit
    , unitEnvironmentLinksDirectory = environmentDirectory
    , unitEnvironmentPurpose = purpose
    } <- readRequest
  let unitIdText = prettyShow requestedUnit
  unit <- case [unit | InstallPlan.Configured unit <- InstallPlan.toList installPlan, elabUnitId unit == requestedUnit] of
    [unit] -> pure unit
    _ -> fail $ "the plan doesn't have the unit " <> unitIdText
  buildPlan@BuildPlan{buildPlanSpecs, buildPlanKeysByUnitId} <- either fail pure (makeBuildPlan componentPlan installPlan)
  spec <- case Map.lookup requestedUnit buildPlanKeysByUnitId >>= (`Map.lookup` buildPlanSpecs) of
    Just spec -> pure spec
    Nothing -> fail $ "the component plan doesn't have the unit " <> unitIdText
  let moduleNames = map (T.pack . prettyShow) (pkgConfigModulesOf spec)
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
    let LibraryOutputs{includeOutputs, libraryOutputs, programOutputs} =
          libraryOutputsFor libraryMap (packageName (buildSpecPackageHeader spec)) (buildSpecComponents spec)
        outputs = List.nub (includeOutputs <> libraryOutputs <> programOutputs)
    createDirectoryIfMissing True environmentDirectory
    builtOutputs <- forM (zip [0 :: Int ..] outputs) $ \(index, output) ->
      (,) output <$> buildLinked (environmentDirectory </> "library-output-" <> show index) output
    pure mempty
      { buildBackendExtraIncludeDirectories = [path </> "include" | (output, path) <- builtOutputs, output `elem` includeOutputs]
      , buildBackendExtraLibDirectories = [path </> "lib" | (output, path) <- builtOutputs, output `elem` libraryOutputs]
      , buildBackendProgramDirectories = [path </> "bin" | (output, path) <- builtOutputs, output `elem` programOutputs]
      }
  databaseEnvironment <- dependencyPackageDatabase sharedConfig installPlan buildPlan buildResult requestedUnit (environmentDirectory </> "package-db")
  toolchainEnvironment <- toolchainProgramDirectories sharedConfig environmentDirectory
  let unitResult = buildResult </> unitIdText
  isReplUnit <- isReplUnitResult unitResult
  configurationEnvironment <- case purpose of
    BuildBackendRepl | isReplUnit -> replCallEnvironment unitResult environmentDirectory
    _ -> pure mempty
      { buildBackendConfigurationFile = Just (unitResult </> "configuration" </> "setup-config")
      , buildBackendConfiguredBuildTree = case purpose of
          BuildBackendRepl -> Just (unitResult </> "build")
          BuildBackendTestBenchmark -> Nothing
      , buildBackendHaddockDirectory =
          if null (elabHaddockTargets unit)
            then Nothing
            else Just (unitResult </> haddockDirectory)
      }
  LBS.putStr (structuredEncode (pkgConfigEnvironment <> libraryEnvironment <> databaseEnvironment <> toolchainEnvironment <> configurationEnvironment))

-- | Whether a unit's entry in a build's result has what its repl reads,
-- instead of its installed files.
isReplUnitResult :: FilePath -> IO Bool
isReplUnitResult unitResult = doesPathExist (unitResult </> replCallLink)

-- | A repl unit's GHCi call and the store paths of what it reads, with
-- links in the environment directory that keep them alive.
replCallEnvironment :: FilePath -> FilePath -> IO BuildBackendEnvironment
replCallEnvironment unitResult environmentDirectory = do
  createDirectoryIfMissing True environmentDirectory
  [configured, replCallFile, extraSourceObjects] <-
    for [replConfiguredLink, replCallLink, replExtraSourceObjectsLink] $ \link -> do
      target <- getSymbolicLinkTarget (unitResult </> link)
      storePath <- either (\_ -> fail $ "the build's " <> link <> " is not in the Nix store: " <> target) pure $
        storeObjectOf (T.pack target)
      buildLinked (environmentDirectory </> link) (opaque storePath)
  replCall <- either fail pure =<< readReplCall replCallFile
  builtObjects <- readExtraSourceObjects extraSourceObjects
  pure mempty
    { buildBackendReplCall = Just replCall
    , buildBackendReplBuildProducts = Just (configured </> "dist")
    , buildBackendReplBuiltObjects = builtObjects
    }

-- | The directories of the plan's programs and the tools that the
-- derivations use, with the user's PATH last. A repl wrapper uses the system's
-- programs, and an editor's wrapper uses the user's. Each backend directory is
-- linked in the environment directory, so that a program that only a test or a
-- repl runs stays alive.
toolchainProgramDirectories :: ElaboratedSharedConfig -> FilePath -> IO BuildBackendEnvironment
toolchainProgramDirectories sharedConfig environmentDirectory = do
  let plannedDirectories =
        List.nub
          [ takeDirectory (programPath program)
          | program <- configuredPrograms (pkgConfigCompilerProgs sharedConfig)
          ]
  tools <- toolsOfWrapper
  let toolPaths = [bash tools, coreutils tools, configureScriptTools tools]
  builtToolDirectories <- forM (zip [0 :: Int ..] toolPaths) $ \(index, path) ->
    (</> "bin") <$> buildLinked (environmentDirectory </> "tool-" <> show index) (opaque path)
  userPath <- maybe [] id <$> lookupEnv "PATH"
  let inherited = List.intercalate ":" (plannedDirectories <> builtToolDirectories <> [userPath])
  pure mempty{buildBackendInheritedPath = Just inherited}

-- | The package database of a unit's library dependencies in a build's
-- result, built and linked at the given path.
dependencyPackageDatabase :: ElaboratedSharedConfig -> ElaboratedInstallPlan -> BuildPlan -> FilePath -> UnitId -> FilePath -> IO BuildBackendEnvironment
dependencyPackageDatabase sharedConfig installPlan BuildPlan{buildPlanSpecs, buildPlanKeysByUnitId} buildResult requestedUnit databaseLink = do
  let dependencies =
        [ elabUnitId dependency
        | planUnit <- InstallPlan.dependencyClosure installPlan [requestedUnit]
        , dependency <- case planUnit of
            InstallPlan.Configured unit -> [unit]
            InstallPlan.Installed unit -> [unit]
            InstallPlan.PreExisting _ -> []
        , elabUnitId dependency /= requestedUnit
        , Just dependencySpec <- [Map.lookup (elabUnitId dependency) buildPlanKeysByUnitId >>= (`Map.lookup` buildPlanSpecs)]
        , buildsLibrary dependencySpec
        ]
  -- A multi-repl session loads the other repl units as home units.
  installedDependencies <- filterM (fmap not . isReplUnitResult . (buildResult </>) . T.unpack . unitText) dependencies
  databasePath <- resultPackageDatabase sharedConfig buildResult installedDependencies (unitText requestedUnit <> "-environment-package-db") databaseLink
  pure mempty{buildBackendPackageDatabase = Just databasePath}

-- | Build a package database for a GHC environment file from the
-- requested units that the build's result has, and print its path and
-- those units. A unit that the latest build didn't build, or built for a
-- repl, has no entries in the result.
packageDatabaseCommand :: IO ()
packageDatabaseCommand = do
  PackageDatabaseRequest
    { packageDatabaseSharedConfig = sharedConfig
    , packageDatabaseResult = buildResult
    , packageDatabaseRequestedUnits = requestedUnits
    , packageDatabaseLink = databaseLink
    } <- readRequest
  registeredUnits <- filterM (\unit -> doesPathExist (buildResult </> prettyShow unit </> "package.conf.d")) requestedUnits
  databasePath <- resultPackageDatabase sharedConfig buildResult registeredUnits "ghc-environment-package-db" databaseLink
  LBS.putStr (structuredEncode (PackageDatabaseAnswer databasePath registeredUnits))

-- | Build the package database of the given units' entries in a build's
-- result, link it at the given path and return its path.
resultPackageDatabase :: ElaboratedSharedConfig -> FilePath -> [UnitId] -> T.Text -> FilePath -> IO FilePath
resultPackageDatabase sharedConfig buildResult units databaseName databaseLink = do
  entryDirectories <- for units $ \unit -> do
    installedFiles <- getSymbolicLinkTarget (buildResult </> T.unpack (unitText unit))
    storePath <- either (\_ -> fail $ "the build's " <> prettyShow unit <> " is not in the Nix store: " <> installedFiles) pure $
      storeObjectOf (T.pack installedFiles)
    pure (rendered (opaque storePath) <> "/package.conf.d")
  ghc <- plannedGhc sharedConfig
  tools <- toolsOfWrapper
  builders <- buildersFromEnvironment wrapperVariable allBuilderKinds
  daemon <- daemonConnection =<< lookupEnv "CABAL_SANDSTONE_DAEMON_SOCKET"
  databaseOrError <- runStoreRpc daemon $ do
    Right database <- insertDerivation declaredStoreOps $
      builderDerivation builders tools databaseName ValueOutput PackageDatabaseBuilder
        (packageDatabaseEnvironment (rendered ghc) entryDirectories)
    pure database
  database <- either (fail . show) pure databaseOrError
  createDirectoryIfMissing True (takeDirectory databaseLink)
  buildLinked databaseLink (built (opaque database))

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

-- | Cabal's script package has an absolute main-is. Stage those sources and
-- make main-is relative so the package doesn't refer to a host path.
stageAbsoluteMainIsSources :: FilePath -> FilePath -> [FilePath] -> IO (FilePath, [FilePath])
stageAbsoluteMainIsSources stagingDirectory sourceDirectory sourceFiles = do
  cabalSources <- forM (filter ((== ".cabal") . takeExtension) sourceFiles) $ \relativePath -> do
    contents <- T.readFile (sourceDirectory </> relativePath)
    let (normalizedLines, mainIsSources) = unzip (map normalizeMainIs (T.lines contents))
        sourceLines = if null mainIsSources then normalizedLines else dropOutputOptions normalizedLines
    pure (relativePath, sourceLines, concat mainIsSources)
  if all (\(_, _, mainIsSources) -> null mainIsSources) cabalSources
    then pure (sourceDirectory, sourceFiles)
    else do
      forM_ sourceFiles $ \relativePath -> do
        createDirectoryIfMissing True (takeDirectory (stagingDirectory </> relativePath))
        copyFile (sourceDirectory </> relativePath) (stagingDirectory </> relativePath)
      forM_ cabalSources $ \(relativePath, normalizedLines, _) ->
        T.writeFile (stagingDirectory </> relativePath) (T.unlines normalizedLines)
      let mainIsSources = concat [sources | (_, _, sources) <- cabalSources]
      forM_ mainIsSources $ \(absolutePath, relativePath) ->
        copyFile absolutePath (stagingDirectory </> relativePath)
      pure (stagingDirectory, List.nub (sourceFiles <> map snd mainIsSources))
  where
    -- Cabal's script package directs GHC to cabal's host build directory.
    -- Sandstone's install derivation chooses the executable's output path.
    dropOutputOptions (option : _outputPath : rest)
      | T.strip option == "-o" = dropOutputOptions rest
    dropOutputOptions (line : rest) = line : dropOutputOptions rest
    dropOutputOptions [] = []

    normalizeMainIs line = case T.words line of
      [field, absolutePathText]
        | field == "main-is:"
        , let absolutePath = T.unpack absolutePathText
        , isAbsolute absolutePath ->
            let relativePath = takeFileName absolutePath
                indentation = T.takeWhile (== ' ') line
             in (indentation <> field <> " " <> T.pack relativePath, [(absolutePath, relativePath)])
      _ -> (line, [])

buildUnitsCommand :: IO ()
buildUnitsCommand = do
  BuildUnitsRequest
    { buildUnitsComponentPlan = componentPlan
    , buildUnitsPlan = installPlan
    , buildUnitsSharedConfig = sharedConfig
    , buildUnitsRootNodes = rootNodes
    , buildUnitsResultLink = resultLink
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

  ghc <- plannedGhc sharedConfig

  BuildPlan{buildPlanSpecs} <- either fail pure (makeBuildPlan componentPlan installPlan)
  neededNodes <- maybe (fail "a root node of the request isn't in its component plan") (pure . map Graph.nodeKey) $
    Graph.closure componentPlan rootNodes
  let neededUnits = Set.fromList [buildSpecUnitId spec | Just spec <- map (`Map.lookup` buildPlanSpecs) neededNodes]
      -- In the plan's order, since the project derivation lists them.
      resultUnits = [elabUnitId unit | InstallPlan.Configured unit <- InstallPlan.toList installPlan, elabUnitId unit `Set.member` neededUnits]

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
      -- The source tarballs that cabal writes or fetches.
      packageTarballs = List.nub
        [ normalise tarball
        | (_, location) <- sourceLocations
        , Just tarball <-
            [ case location of
                LocalTarballPackage path -> Just path
                RemoteTarballPackage _ path -> path
                RemoteSourceRepoPackage _ path -> path
                _ -> Nothing
            ]
        ]

  projectDerivation <- withSystemTempDirectory "cabal-sandstone" $ \temporaryDirectory -> do
    let planFile = temporaryDirectory </> "cabal-plan"
    packageSources <- forM packageDirectories $ \(directory, sourcePackage) -> do
      files <- projectFiles directory
      sourceFiles <- packageSourceFiles directory files "."
      (stagedDirectory, stagedSourceFiles) <-
        stageAbsoluteMainIsSources (temporaryDirectory </> "source-" <> prettyShow sourcePackage) directory sourceFiles
      pure (directory, sourcePackage, stagedDirectory, stagedSourceFiles)

    projectDerivationOrError <- runStoreRpc daemon $ do
      let insert path name = do
            Right inserted <- insertFileFromPath declaredStoreOps path name
            pure inserted
          insertBuilder derivation = do
            Right inserted <- insertDerivation declaredStoreOps derivation
            pure inserted
          stageHaddockPath path = do
            inserted <- insert path (storeNameify (T.pack ("haddock-" <> takeFileName (dropTrailingPathSeparator (normalise path)))))
            pure (T.unpack (contextText (renderStorePath inserted)))
          stageHaddockPaths unit = do
            css <- traverse stageHaddockPath (elabHaddockCss unit)
            hscolourCss <- traverse stageHaddockPath (elabHaddockHscolourCss unit)
            resourcesDirectory <- traverse stageHaddockPath (elabHaddockResourcesDir unit)
            pure unit
              { elabHaddockCss = css
              , elabHaddockHscolourCss = hscolourCss
              , elabHaddockResourcesDir = resourcesDirectory
              }

      stagedPlanPackages <- forM (InstallPlan.toList installPlan) $ \case
        InstallPlan.Configured unit -> InstallPlan.Configured <$> stageHaddockPaths unit
        InstallPlan.Installed unit -> InstallPlan.Installed <$> stageHaddockPaths unit
        InstallPlan.PreExisting installed -> pure (InstallPlan.PreExisting installed)
      let stagedInstallPlan = InstallPlan.new (InstallPlan.planIndepGoals installPlan) (Graph.fromDistinctList stagedPlanPackages)
      liftIO $ LBS.writeFile planFile (Binary.encode (componentPlan, stagedInstallPlan, sharedConfig))
      plan <- insert planFile "cabal-plan"
      directorySources <- forM packageSources $ \(sourceKey, _, sourceDirectory, sourceFiles) ->
        (,) sourceKey . LocalPackageFiles <$> insertSourceFiles declaredStoreOps sourceDirectory sourceFiles
      tarballSources <- forM packageTarballs $ \tarball ->
        (,) tarball . LocalPackageTarball <$> insert tarball (storeNameify (T.pack (takeFileName tarball)))
      let sources = directorySources <> tarballSources

      -- The same derivation as cabal planned with.
      compilerDescription <- insertBuilder $ compilerDescriptionDerivation builders tools backendGhcDerivingPath systemDependencies
      let compilerDescriptionOutput = built (opaque compilerDescription)

      insertBuilder $
        builderDerivation builders tools "project.drv" (DerivationOutput []) ProjectBuilder $
          [ ("plan", renderStorePath plan)
          , ("compilerDescription", rendered compilerDescriptionOutput)
          , ("projectDescription", "")
          , ("ghc", rendered ghc)
          , ("pkgConfigMap", maybe "" rendered pkgConfigMap)
          , ("libraryMap", maybe "" rendered libraryMap)
          , ("systemDependencies", argumentLines (map rendered systemDependencies))
          , ("units", argumentLines [textWithoutContext (T.pack (prettyShow resultUnit)) | resultUnit <- resultUnits])
          -- The plan names these, and the builder writes derivations that
          -- run them.
          , ("programs", argumentLines (map rendered programStoreObjects))
          ]
            <> packageSourcesEnvironment sources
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
  outputStyle <- outputStyleFromEnvironment
  case outputStyle of
    NixBuildLogs -> T.hPutStrLn stderr $ "building " <> installable
    _ -> pure ()
  let nixArguments = ["--extra-experimental-features", "nix-command ca-derivations dynamic-derivations"] <> storeArguments
      -- The result link keeps the latest build's result for later commands.
      buildProject = runNixBuild outputStyle (planUnits installPlan)
        (nixArguments <> ["build", "--out-link", resultLink, "--print-out-paths", T.unpack installable])
  -- Each rebuild can expose a deleted derivation one level deeper, so this
  -- retries until the set of deleted derivations stops changing.
  let buildAfterCollection previouslyInvalid = \case
        NixBuildSucceeded printedOutput -> pure printedOutput
        NixBuildFailed nixExit invalidDerivations
          | Set.null invalidDerivations || invalidDerivations == previouslyInvalid -> exitWith nixExit
          | otherwise -> do
              T.hPutStrLn stderr $
                "Building the generated derivations again, since garbage collection deleted "
                  <> T.intercalate ", " (Set.toList invalidDerivations)
              rebuildGeneratedDerivations nixArguments (T.unpack (contextText (renderStorePath projectDerivation)))
              buildAfterCollection invalidDerivations =<< buildProject
  printedOutPaths <- buildAfterCollection Set.empty =<< buildProject
  buildResult <- case lines printedOutPaths of
    [path] -> pure path
    _ -> fail $ "nix build printed more than one path: " <> printedOutPaths
  keepResultForCommand daemon (takeDirectory resultLink </> "command-results") buildResult
  LBS.putStr (structuredEncode (BuildUnitsAnswer buildResult))

-- | Add a garbage collector root for the calling cabal process, so a later
-- build that replaces the result link can't free a result that a running
-- command uses. Drops the roots of processes that have exited.
keepResultForCommand :: StoreConnection -> FilePath -> FilePath -> IO ()
keepResultForCommand daemon rootsDirectory buildResult = do
  createDirectoryIfMissing True rootsDirectory
  roots <- listDirectory rootsDirectory
  forM_ roots $ \root -> case readMaybe root of
    Just commandProcess -> do
      running <- processIsRunning (fromInteger commandProcess)
      unless running $ removePathForcibly (rootsDirectory </> root)
    Nothing -> pure ()
  command <- getParentProcessID
  storePath <- either fail pure (parseStorePath (T.pack buildResult))
  runStoreRpc daemon (addPermRoot storePath (rootsDirectory </> show command))
    >>= either (fail . show) (\_ -> pure ())

processIsRunning :: ProcessID -> IO Bool
processIsRunning process =
  (True <$ signalProcess nullSignal process) `catch` (pure . not . isDoesNotExistError)


planUnits :: ElaboratedInstallPlan -> [PlanUnit]
planUnits installPlan =
  [ PlanUnit
      { planUnitId = T.pack (prettyShow (installedUnitId elab))
      , planUnitStoreName = unitText (installedUnitId elab)
      , planUnitDisplayName = T.pack (prettyShow (elabPkgSourceId elab)) <> componentName elab
      , planUnitLocal = elabLocalToProject elab
      }
  | InstallPlan.Configured elab <- InstallPlan.toList installPlan
  ]
  where
    componentName elab = case elabPkgOrComp elab of
      ElabComponent component -> maybe "" (\name -> " (" <> T.pack (prettyShow name) <> ")") (compComponentName component)
      ElabPackage _ -> ""

-- | The GHC of the compiler description that cabal planned with. The
-- derivations run it.
plannedGhc :: ElaboratedSharedConfig -> IO SingleDerivedPath
plannedGhc sharedConfig = do
  compilerPath <- case lookupProgram ghcProgram (pkgConfigCompilerProgs sharedConfig) of
    Just configured -> pure (programPath configured)
    Nothing -> fail "cabal's plan doesn't name ghc"
  let fromStorePath path = either (\_ -> fail $ "the compiler is not in the Nix store: " <> path) (pure . opaque) $
        storeObjectOf (T.pack path)
  case storeObjectOf (T.pack compilerPath) of
    Right compilerStoreObject -> pure (opaque compilerStoreObject)
    Left _ -> fromStorePath =<< canonicalizePath compilerPath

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
