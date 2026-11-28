-- | The builder of a unit plan derivation, for one component of a
-- package with @build-type: Simple@. Its output is a derivation that
-- installs the unit from per-module compile derivations.
--
-- A library unit's plan derivation also writes a package database entry
-- and a module map before the library is built, so dependent units
-- don't wait for it.
module CabalSandstone.UnitPlan
  ( unitPlanBuilder
  , unitPlanEnvironment
  , UnitPlanInputs (..)
  , configureUnitBuilder
  , plannedRegistrationBuilder
  , configureUnitEnvironment
  , ConfigureUnitInputs (..)
  , DependencyDatabase (..)
  , DependencyUnit (..)
  , DependencyAvailability (..)
  , asPlannedEntry
  ) where

import Control.Monad (forM_, unless, when)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString qualified as BS
import Data.Char (isSpace)
import Data.Graph (reachable, vertices)
import Data.List qualified as List
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import Data.Traversable (for)
import Data.Validation (Validation (..))
import Distribution.InstalledPackageInfo (InstalledPackageInfo, showInstalledPackageInfo)
import Distribution.InstalledPackageInfo qualified as IPI
import Distribution.PackageDescription (BuildInfo (installIncludes), Library (libBuildInfo), PackageDescription (dataDir, dataFiles, extraSrcFiles, specVersion), packageDescription)
import Distribution.Simple.Configure (getPersistBuildConfig)
import Distribution.Simple.Install (installIncludeFiles)
import Distribution.Simple.InstallDirs (CopyDest (NoCopyDest), InstallDirs (dynlibdir, libdir))
import Distribution.Simple.LocalBuildInfo (absoluteComponentInstallDirs)
import Distribution.Simple.Register (generalInstalledPackageInfo)
import Distribution.Types.AbiHash (mkAbiHash)
import Distribution.Types.Component (Component (CLib))
import Distribution.Types.ComponentLocalBuildInfo (ComponentLocalBuildInfo (componentUnitId))
import Distribution.Types.LocalBuildInfo (LocalBuildInfo (localPkgDescr), allTargetsInBuildOrder')
import Distribution.Types.TargetInfo (TargetInfo (targetCLBI, targetComponent))
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Program.GHC (GhcCall, ghcCallArguments)
import Distribution.Simple.Setup (ExtraSourceCommand (..), readCommandsFile)
import Distribution.Types.BuildType (BuildType)
import Distribution.Simple.Glob (matchDirFileGlob)
import Distribution.Simple.PackageDescription (readGenericPackageDescription)
import Distribution.Utils.Path (getSymbolicPath, makeSymbolicPath)
import Distribution.Verbosity (defaultVerbosityHandles, mkVerbosity, silent)
import System.Directory
import System.Environment (getEnv)
import System.FilePath (normalise, takeDirectory, takeExtension, (</>))
import System.Nix.DerivedPath (SingleDerivedPath)
import System.Nix.StringContext (ContextText, contextText, textWithoutContext)
import Sandstone.WriteDerivation (intercalateContext)
import System.Process hiding (env)

import Sandstone.CompileModules hiding (compileDerivation)
import Sandstone.GhcMakefile.Graph
import Sandstone.GhcMakefile.Parse
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, out)

import CabalSandstone.CompilerDescription (builderVerbosity)
import CabalSandstone.Derivations
import CabalSandstone.GhcArguments
import CabalSandstone.InstallUnit
import CabalSandstone.ModuleMap
import CabalSandstone.Tools

-- | A library unit that the unit depends on, directly or not.
data DependencyUnit = DependencyUnit
  { dependencyName :: Text
  , dependencyInstalledUnit :: SingleDerivedPath
  -- ^ The installed library, as an input of the derivations that link
  -- with it or run its code.
  , dependencyAvailability :: DependencyAvailability
  }

-- | What the unit's plan derivation has of a dependency.
data DependencyAvailability
  = -- | The outputs of the dependency's plan derivation: its package
    -- database entry and its module map. The dependency itself is not
    -- built yet.
    PlannedModules ContextText ContextText
  | -- | The installed dependency's store path, for a library that is
    -- built whole and for the libraries it depends on.
    InstalledUnit ContextText

data UnitPlanInputs = UnitPlanInputs
  { unitGhc :: ContextText
  , unitSource :: ContextText
  -- ^ The source directory of the unit's package.
  , unitSkeleton :: ContextText
  -- ^ The package's skeleton, for the install derivation.
  , unitConfigured :: ContextText
  -- ^ The output of the unit's configure derivation.
  , unitConfiguration :: ContextText
  -- ^ The configure derivation's output with the configuration, for the
  -- install derivation.
  , unitDependencies :: [DependencyUnit]
  , unitBuildTools :: [ContextText]
  -- ^ The store paths of the installed executables that the unit needs
  -- to be built, such as a preprocessor.
  , unitPkgConfigDirectoryLists :: [ContextText]
  -- ^ The files that list the pkg-config directories of the unit's
  -- pkg-config modules.
  , unitSystemDependencies :: [ContextText]
  , unitLibraryOutputs :: [ContextText]
  -- ^ The outputs of the unit's @extra-libraries@, whose directories its
  -- configure arguments name.
  , unitIsLibrary :: Bool
  -- ^ A library's plan writes a module map for the units that depend on
  -- it.
  , unitBuildType :: BuildType
  -- ^ The build type whose hooks the install derivation runs.
  }

-- | The variables that the builder reads, next to those that every
-- builder gets.
unitPlanEnvironment :: UnitPlanInputs -> [(Text, ContextText)]
unitPlanEnvironment inputs =
  [ ("ghc", unitGhc inputs)
  , ("source", unitSource inputs)
  , ("skeleton", unitSkeleton inputs)
  , ("configured", unitConfigured inputs)
  , ("configuration", unitConfiguration inputs)
  , ("dependencyUnits", argumentLines (map renderDependencyUnit (unitDependencies inputs)))
  , ("buildTools", argumentLines (unitBuildTools inputs))
  , ("pkgConfigDirectoryLists", argumentLines (unitPkgConfigDirectoryLists inputs))
  , ("systemDependencies", argumentLines (unitSystemDependencies inputs))
  , ("libraryOutputs", argumentLines (unitLibraryOutputs inputs))
  , ("isLibrary", if unitIsLibrary inputs then "1" else "")
  , ("buildType", textWithoutContext (T.pack (prettyShow (unitBuildType inputs))))
  ]

renderDependencyUnit :: DependencyUnit -> ContextText
renderDependencyUnit dependency = intercalateContext "\t" $
  [textWithoutContext (dependencyName dependency), derivingPathText (dependencyInstalledUnit dependency)]
    <> case dependencyAvailability dependency of
      PlannedModules registration modules -> ["planned", registration, modules]
      InstalledUnit installed -> ["installed", installed]

-- | A dependency unit as a builder reads it, from the text of its
-- environment.
parseDependencyUnit :: Text -> Either String DependencyUnit
parseDependencyUnit line = case T.splitOn "\t" line of
  [name, installedUnit, "planned", registration, modules] ->
    (\parsed -> DependencyUnit name parsed (PlannedModules (textWithoutContext registration) (textWithoutContext modules))) <$> parseDerivingPath installedUnit
  [name, installedUnit, "installed", installed] ->
    (\parsed -> DependencyUnit name parsed (InstalledUnit (textWithoutContext installed))) <$> parseDerivingPath installedUnit
  _ -> Left $ "not a dependency unit: " <> T.unpack line

-- | A dependency's package database entries, for configuring a unit.
data DependencyDatabase
  = -- | The entry that the dependency's plan writes before the dependency
    -- is built.
    PlannedRegistration ContextText
  | -- | The installed dependency.
    InstalledDatabase ContextText

data ConfigureUnitInputs = ConfigureUnitInputs
  { configureGhc :: ContextText
  , configureSkeleton :: ContextText
  , configureInstallName :: Text
  -- ^ The name of the unit's install derivation, for the prefix.
  , configurePlanArguments :: [ContextText]
  , configureDependencyDatabases :: [(Text, DependencyDatabase)]
  -- ^ By unit name.
  , configureBuildTools :: [ContextText]
  , configurePkgConfigDirectoryLists :: [ContextText]
  , configureSystemDependencies :: [ContextText]
  , configureBuildType :: BuildType
  -- ^ The build type whose hooks configure runs.
  , configureRegistrationUnitName :: Maybe Text
  -- ^ For a library: the name of its package database entry, which the
  -- derivation writes to its @registration@ output.
  }

-- | The variables of a configure derivation. They name the dependencies'
-- entries by output placeholders only, not by the dependencies' plan
-- derivations, so an edit in a dependency doesn't change the derivation
-- once Nix has resolved the placeholders.
configureUnitEnvironment :: ConfigureUnitInputs -> [(Text, ContextText)]
configureUnitEnvironment inputs =
  [ ("ghc", configureGhc inputs)
  , ("skeleton", configureSkeleton inputs)
  , ("installName", textWithoutContext (configureInstallName inputs))
  , ("configureArguments", argumentLines (configurePlanArguments inputs))
  , ( "dependencyDatabases"
    , argumentLines
        [ intercalateContext "\t" $ textWithoutContext name : case database of
            PlannedRegistration registration -> ["planned", registration]
            InstalledDatabase installed -> ["installed", installed]
        | (name, database) <- configureDependencyDatabases inputs
        ]
    )
  , ("buildTools", argumentLines (configureBuildTools inputs))
  , ("pkgConfigDirectoryLists", argumentLines (configurePkgConfigDirectoryLists inputs))
  , ("systemDependencies", argumentLines (configureSystemDependencies inputs))
  , ("buildType", textWithoutContext (T.pack (prettyShow (configureBuildType inputs))))
  , ("registrationUnitName", maybe "" textWithoutContext (configureRegistrationUnitName inputs))
  ]

-- | Configure a unit on its package's skeleton and write its compiler
-- calls. The output has the configured build directory, without the
-- configuration itself, the file of compiler calls for the Haskell
-- modules, and for a unit with extra sources, the file of their compiler
-- calls. The @configuration@ output has the configuration. A library's
-- @registration@ output has its package database entry, and its
-- @headers@ output its @install-includes@.
configureUnitBuilder :: IO ()
configureUnitBuilder = do
  ghc <- T.pack <$> getEnv "ghc"
  skeleton <- getEnv "skeleton"
  installName <- T.pack <$> getEnv "installName"
  planConfigureArguments <- fromArgumentLines . T.pack <$> getEnv "configureArguments"
  databases <- either fail pure . traverse parseDependencyDatabase . fromArgumentLines . T.pack =<< getEnv "dependencyDatabases"
  buildTools <- fromArgumentLines . T.pack <$> getEnv "buildTools"
  pkgConfigDirectoryLists <- fromArgumentLines . T.pack <$> getEnv "pkgConfigDirectoryLists"
  systemDependencies <- fromArgumentLines . T.pack <$> getEnv "systemDependencies"
  coreutilsPath <- T.pack <$> getEnv "coreutils"
  configureScriptTools <- T.pack <$> getEnv "configureScriptTools"
  buildType <- parseBuildType =<< getEnv "buildType"
  outputPath <- getEnv "out"
  configurationPath <- getEnv "configuration"
  registrationUnitName <- getEnv "registrationUnitName"
  buildTop <- getEnv "NIX_BUILD_TOP"
  let work = buildTop </> "work"
      commandsFile = buildTop </> "haskell-module-commands"
      spliceCommandsFile = buildTop </> spliceCommandsName
      extraSourceCommandsFile = buildTop </> extraSourceCommandsName
      packageDbOf name = dependencyDirectory name <> "/package.conf.d"
  useProgramsAndSystemDependencies
    (firstProgramDirectories coreutilsPath configureScriptTools (Just buildType))
    buildTools pkgConfigDirectoryLists systemDependencies
  callProcess "cp" ["-r", "--no-preserve=mode", skeleton, work]
  forM_ databases $ \(name, database) -> do
    let packageDb = work </> T.unpack (packageDbOf name)
    createDirectoryIfMissing True (takeDirectory packageDb)
    case database of
      PlannedRegistration registration -> callProcess "cp" ["-r", "--no-preserve=mode", T.unpack (contextText registration), packageDb]
      InstalledDatabase installed -> createDirectoryLink (T.unpack (contextText installed) </> "package.conf.d") packageDb
  withCurrentDirectory work $ do
    runCabalWithHooks buildType $ "configure" : map contextText
      (configureArgumentsFor installName (textWithoutContext ghc)
        (map textWithoutContext planConfigureArguments)
        (map (textWithoutContext . packageDbOf . fst) databases))
    runCabalWithHooks buildType
      [ "build"
      , "--write-haskell-module-commands=" <> T.pack commandsFile
      , "--write-haskell-module-splice-commands=" <> T.pack spliceCommandsFile
      , "--write-extra-source-commands=" <> T.pack extraSourceCommandsFile
      ]
  createDirectoryIfMissing True outputPath
  callProcess "cp" ["-r", "--no-preserve=mode", work </> "dist", outputPath </> "dist"]
  -- The install derivation links with the configuration, which changes
  -- with the package databases. ghc doesn't read it, so the compile
  -- derivations don't get it.
  createDirectoryIfMissing True configurationPath
  renameFile (outputPath </> "dist" </> "setup-config") (configurationPath </> "setup-config")
  removePathForcibly (outputPath </> "dist" </> "cache")
  -- A ./configure script's log names the C compiler's temporary files, so
  -- it differs on every run; ghc reads neither it nor config.status.
  removePathForcibly (outputPath </> "dist" </> "build" </> "config.log")
  removePathForcibly (outputPath </> "dist" </> "build" </> "config.status")
  forM_ [("haskell-module-commands", commandsFile), (spliceCommandsName, spliceCommandsFile)] $ \(name, file) -> do
    hasCommands <- doesFileExist file
    if hasCommands
      then copyFile file (outputPath </> name)
      else writeFile (outputPath </> name) ""
  hasExtraSourceCommands <- doesFileExist extraSourceCommandsFile
  when hasExtraSourceCommands $
    copyFile extraSourceCommandsFile (outputPath </> extraSourceCommandsName)
  unless (null registrationUnitName) $ do
    registrationPath <- getEnv "registration"
    headersPath <- getEnv "headers"
    withCurrentDirectory work $
      writeConfiguredRegistration (T.unpack ghc) registrationUnitName registrationPath headersPath

-- | Write a library's package database entry from its configuration, before
-- it's built, and copy its @install-includes@ to the headers output. The
-- entry has the include directories that the installed entry gets: those
-- of pkg-config, of a configure script's @.buildinfo@ and of the headers.
writeConfiguredRegistration :: FilePath -> String -> FilePath -> FilePath -> IO ()
writeConfiguredRegistration ghc unitName registrationPath headersPath = do
  configuration <- getPersistBuildConfig Nothing (makeSymbolicPath "dist")
  let package = localPkgDescr configuration
  (library, component) <- case [(library, targetCLBI target) | target <- allTargetsInBuildOrder' package configuration, CLib library <- [targetComponent target]] of
    [libraryAndComponent] -> pure libraryAndComponent
    _ -> fail $ "the configuration of " <> unitName <> " doesn't have one library"
  let buildInfo = libBuildInfo library
  createDirectoryIfMissing True headersPath
  installIncludeFiles builderVerbosity buildInfo configuration component headersPath
  let installDirectories = absoluteComponentInstallDirs package configuration (componentUnitId component) NoCopyDest
      entry =
        generalInstalledPackageInfo
          (const [headersPath | not (null (installIncludes buildInfo))])
          package
          (mkAbiHash "")
          library
          configuration
          component
          installDirectories
      -- A dependent's hsc2hs links with the library's extra-libraries, so
      -- the entry keeps their directories.
      withoutOwnLibraryDirectories = filter (`notElem` [libdir installDirectories, dynlibdir installDirectories])
      plannedEntry =
        (asPlannedEntry entry)
          { IPI.libraryDirs = withoutOwnLibraryDirectories (IPI.libraryDirs entry)
          , IPI.libraryDirsStatic = withoutOwnLibraryDirectories (IPI.libraryDirsStatic entry)
          , IPI.libraryDynDirs = withoutOwnLibraryDirectories (IPI.libraryDynDirs entry)
          }
  createDirectoryIfMissing True registrationPath
  writeFile (registrationPath </> unitName <> ".conf") (showInstalledPackageInfo plannedEntry)
  callProcess (ghc </> "bin/ghc-pkg") ["recache", "--package-db=" <> registrationPath]

-- | A library's package database entry for dependents that are built before
-- the library: its interfaces are in @${pkgroot}/interfaces@, and it doesn't
-- name libraries or documentation.
asPlannedEntry :: InstalledPackageInfo -> InstalledPackageInfo
asPlannedEntry entry =
  entry
    { IPI.importDirs = ["${pkgroot}/interfaces"]
    , IPI.libraryDirs = []
    , IPI.libraryDirsStatic = []
    , IPI.libraryDynDirs = []
    , IPI.libraryBytecodeDirs = []
    , IPI.hsLibraries = []
    , IPI.haddockInterfaces = []
    , IPI.haddockHTMLs = []
    }

-- | Cabal's calls for the unit's modules when they have splices, which
-- also build objects in the compiler's own way for the splices to load.
spliceCommandsName :: FilePath
spliceCommandsName = "haskell-module-splice-commands"

-- | The file of the configure derivation's output with the compiler calls
-- of the unit's C, C++, assembly and C-- sources. Cabal writes it only for
-- a unit that has such sources.
extraSourceCommandsName :: FilePath
extraSourceCommandsName = "extra-source-commands"

-- | The compiler calls of a unit's extra sources, by source, one call
-- per way.
readExtraSourceCommands :: FilePath -> IO [(FilePath, [ExtraSourceCommand])]
readExtraSourceCommands configuredDirectory = do
  let file = configuredDirectory </> extraSourceCommandsName
  exists <- doesFileExist file
  commands <- if exists then either fail pure =<< readCommandsFile file else pure []
  pure
    [ (source, filter ((== source) . extraSourceFile) commands)
    | source <- List.nub (map extraSourceFile commands)
    ]

-- | Write a library's package database entry from before it is built,
-- with the database's cache.
plannedRegistrationBuilder :: IO ()
plannedRegistrationBuilder = do
  ghc <- getEnv "ghc"
  unitName <- getEnv "unitName"
  entry <- T.pack <$> getEnv "entry"
  outputPath <- getEnv "out"
  createDirectoryIfMissing True outputPath
  T.writeFile (outputPath </> unitName <> ".conf") entry
  callProcess (ghc </> "bin/ghc-pkg") ["recache", "--package-db=" <> outputPath]

parseDependencyDatabase :: Text -> Either String (Text, DependencyDatabase)
parseDependencyDatabase line = case T.splitOn "\t" line of
  [name, "planned", registration] -> Right (name, PlannedRegistration (textWithoutContext registration))
  [name, "installed", installed] -> Right (name, InstalledDatabase (textWithoutContext installed))
  _ -> Left $ "not a dependency database: " <> T.unpack line

unitPlanBuilder :: IO ()
unitPlanBuilder = do
  let storePathFromEnvironment variable = either fail pure . parseStorePath . T.pack =<< getEnv variable

  ghc <- storePathFromEnvironment "ghc"
  -- A package of a repository can be in a directory of the store
  -- object with the repository's source.
  sourceDirectory <- T.pack <$> getEnv "source"
  skeletonDirectory <- T.pack <$> getEnv "skeleton"
  skeleton <- either fail pure (storeObjectOf skeletonDirectory)
  let skeletonSubpath = T.dropWhile (== '/') (T.drop (T.length (contextText (renderStorePath skeleton))) skeletonDirectory)
  skeletonDirectoryText <- either fail pure (pathInStoreText skeletonDirectory)
  configuredDirectory <- getEnv "configured"
  configuration <- storePathFromEnvironment "configuration"
  configured <- either fail pure (storeObjectOf (T.pack configuredDirectory))
  tools <- toolsFromEnvironment id
  builders <- buildersOfBuilder UnitPlanBuilder
  platform <- T.pack <$> getEnv "system"
  planName <- T.pack <$> getEnv "name"
  installName <- case T.stripSuffix ".drv" planName of
    Nothing -> fail $ "the name of a unit plan derivation must end in .drv, because its output is a derivation: " <> show planName
    Just name -> pure name
  buildTop <- getEnv "NIX_BUILD_TOP"
  dependencies <- either fail pure . traverse parseDependencyUnit . fromArgumentLines . T.pack =<< getEnv "dependencyUnits"
  isLibrary <- not . null <$> getEnv "isLibrary"
  buildType <- parseBuildType =<< getEnv "buildType"
  buildTools <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "buildTools"
  pkgConfigDirectoryLists <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "pkgConfigDirectoryLists"
  systemDependencies <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "systemDependencies"
  libraryOutputs <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "libraryOutputs"
  let plannedDependencies =
        [ (dependency, registration, modules)
        | dependency <- dependencies
        , PlannedModules registration modules <- [dependencyAvailability dependency]
        ]
      installedDependencies =
        [ (dependency, installed)
        | dependency <- dependencies
        , InstalledUnit installed <- [dependencyAvailability dependency]
        ]

  extraSourceCommands <- readExtraSourceCommands configuredDirectory

  dependencyMaps <- fmap Map.fromList $ for plannedDependencies $ \(dependency, _, modules) -> do
    text <- T.readFile (T.unpack (contextText modules))
    moduleMap <- either fail pure (parseModuleMap text)
    pure (dependencyName dependency, moduleMap)

  let ghcText = renderStorePath ghc
      ghcBin = T.unpack (contextText ghcText) </> "bin"
      workingDirectoryName = "work"
      work = buildTop </> workingDirectoryName
      haskellModuleCommands = configuredDirectory </> "haskell-module-commands"
      packageDbOf dependency = dependencyDirectory (dependencyName dependency) <> "/package.conf.d"
      programInputs = buildTools <> systemDependencies

  -- Cabal runs preprocessors, and ghc runs the programs that a module
  -- names with -pgmF. Like the configure derivation, they find the library
  -- outputs on the search paths too.
  let searchPathDependencies = systemDependencies <> libraryOutputs
  let plainStorePathText = contextText . renderStorePath
  useProgramsAndSystemDependencies
    [plainStorePathText (coreutils tools) <> "/bin"]
    (map plainStorePathText buildTools)
    (map plainStorePathText pkgConfigDirectoryLists)
    (map plainStorePathText searchPathDependencies)

  callProcess "cp" ["-r", "--no-preserve=mode", T.unpack sourceDirectory, work]
  -- The configured build directory has the generated modules and headers
  -- that the compiler's arguments name.
  callProcess "cp" ["-rT", "--no-preserve=mode", configuredDirectory </> "dist", work </> "dist"]

  -- A planned dependency is not built yet. Its entry in a package
  -- database lets Cabal configure against it, and an empty file for
  -- each of its interfaces lets @ghc -M@ find its modules.
  forM_ plannedDependencies $ \(dependency, registration, _) -> do
    let packageDb = work </> T.unpack (packageDbOf dependency)
        interfaces = work </> T.unpack (interfaceDirectoryOf (dependencyName dependency))
    createDirectoryIfMissing True (takeDirectory packageDb)
    callProcess "cp" ["-r", "--no-preserve=mode", T.unpack (contextText registration), packageDb]
    forM_ (maybe [] Map.keys (Map.lookup (dependencyName dependency) dependencyMaps)) $ \path ->
      forM_ ["hi", "dyn_hi"] $ \extension -> do
        let interfaceFile = interfaces </> T.unpack path <> "." <> extension
        createDirectoryIfMissing True (takeDirectory interfaceFile)
        writeFile interfaceFile ""
  forM_ installedDependencies $ \(dependency, installed) -> do
    let packageDb = work </> T.unpack (packageDbOf dependency)
    createDirectoryIfMissing True (takeDirectory packageDb)
    createDirectoryLink (T.unpack (contextText installed) </> "package.conf.d") packageDb

  (graph, lookupVertex, recordedCalls, sourceFiles, cppIncludedFiles, outputDirectory, headers, spliceInputFiles, packageImports) <- withCurrentDirectory work $ do
    -- Cabal calls the compiler once per way that it can't add to another
    -- call with -dynamic-too, the compiler's own way first. A library
    -- without modules, such as one that only exists for older compilers,
    -- gets no call, and its plan has no compile derivations.
    recordedCalls <- either fail pure =<< readCommandsFile haskellModuleCommands :: IO [GhcCall]
    outputDirectory <- case recordedCalls of
      [] -> pure "."
      firstCall : _ -> either fail pure (outputDirectoryOf firstCall)

    moduleGraphMakefile <- case recordedCalls of
      [] -> pure ""
      firstCall : _ -> do
        callProcess (ghcBin </> "ghc") $
          ["-M", "-include-pkg-deps", "-include-cpp-deps", "-dep-makefile", buildTop </> "module-graph.mk"]
            <> ghcCallArguments (dependencyCall firstCall)
        T.readFile (buildTop </> "module-graph.mk")

    let (unitMakefile, packageImports) = splitPackageImports moduleGraphMakefile
    let (makefile, sourceFiles, cppIncludedFiles) = remapMakefile outputDirectory unitMakefile
    (graph, lookupVertex) <- case parseMakefile makefile of
      Failure errors -> fail $ show errors
      Success parsed -> pure parsed

    headers <- includeDirectoryHeaders (concatMap packageIncludeDirectories (take 1 recordedCalls))
    statedFiles <- packageExtraFiles work
    packageFiles <- nonHaskellFilesBelow "."
    let spliceInputFiles = List.nub (statedFiles <> packageFiles)
    pure (graph, lookupVertex, recordedCalls, sourceFiles, cppIncludedFiles, outputDirectory, headers, spliceInputFiles, packageImports)

  let moduleOf = (\(module', _, _) -> module') . lookupVertex
      sourcePathOf module' = Map.findWithDefault
        (pathNoExt module' <> "." <> T.unpack (sourceExt module'))
        (pathNoExt module', sourceExt module')
        sourceFiles
      builtDerivation = built . opaque
      modulePathOf module' = T.pack (pathNoExt module')

      -- The makefile names an importing module by its object file.
      objectModulePath object =
        let withoutDirectory = maybe object id (T.stripPrefix (outputDirectory <> "/") object)
        in fst (T.breakOn "." withoutDirectory)

  -- What each module imports from the planned dependencies itself.
  importedByModule <- either fail pure $ fmap (Map.fromListWith Set.union) $
    for packageImports $ \packageImport ->
      (,) (objectModulePath (importingObject packageImport))
        <$> neededInterfaces dependencyMaps (importedUnit packageImport) (importedModulePath packageImport)

  let -- @ghc@ can read the interfaces of the modules that a module
      -- imports, directly or not, so it gets those of the dependencies
      -- that any of them imports.
      dependencyInterfaces :: Map Module (Set InterfaceSource)
      dependencyInterfaces = Map.fromList
        [ ( moduleOf vertex
          , Set.unions
              [ Map.findWithDefault Set.empty (modulePathOf (moduleOf imported)) importedByModule
              | imported <- reachable graph vertex
              ]
          )
        | vertex <- vertices graph
        ]
      externalInterfacesOf module' =
        [ ExternalInterface (interfaceDirectoryOf (unitName interface)) (compileDerivation interface)
        | interface <- Set.toList (Map.findWithDefault Set.empty module' dependencyInterfaces)
        ]

  -- Each compile derivation gets its own module's source, so the dist
  -- that they share leaves out the sources that Cabal's preprocessors
  -- write there. Otherwise an edit of one .hsc file compiles the whole
  -- unit again.
  let sharedBuildDirectory = buildTop </> "shared-dist"
      generatedSources =
        [ generated
        | module' <- map moduleOf (vertices graph)
        , Just generated <- [List.stripPrefix "dist/" (normalise (sourcePathOf module'))]
        ]
  callProcess "cp" ["-rT", "--no-preserve=mode", configuredDirectory </> "dist", sharedBuildDirectory]
  forM_ generatedSources $ \generated -> removePathForcibly (sharedBuildDirectory </> generated)

  let unitHasSplices = any callEnablesSplices (take 1 recordedCalls)
  modulesWithSplices <- fmap (Set.fromList . concat) $ for (map moduleOf (vertices graph)) $ \module' -> do
    moduleSource <- T.decodeUtf8Lenient <$> BS.readFile (work </> sourcePathOf module')
    pure [module' | unitHasSplices || sourceEnablesSplices moduleSource]

  -- Cabal builds objects in the compiler's own way for splices only when
  -- the component's extensions turn on Template Haskell, so the
  -- configure derivation asks for those calls separately.
  moduleCalls <- map moduleCall <$>
    if Set.null modulesWithSplices
      then pure recordedCalls
      else either fail pure =<< readCommandsFile (configuredDirectory </> spliceCommandsName)

  connection <- builderStoreConnection
  installDerivationOrError <- runBuilderRpc connection $ do
    let insert path name = do
          Right inserted <- insertFileFromPath remoteStoreOps path name
          pure inserted

    -- One directory with all of the files, so that a compile derivation
    -- copies them with one command. A package can state thousands.
    let packageFilesEntry name files
          | null files = pure []
          | otherwise = do
              let tree = buildTop </> T.unpack name
              liftIO $ forM_ files $ \relative -> do
                createDirectoryIfMissing True (takeDirectory (tree </> relative))
                copyFile (work </> relative) (tree </> relative)
              inserted <- insert tree name
              pure [WorkingDirectoryEntry "." (opaque inserted) ""]
    -- The C stub of a foreign import capi includes a header, which ghc -M
    -- doesn't report.
    headerEntries <- packageFilesEntry "headers" headers
    sharedBuildDirectoryObject <- insert sharedBuildDirectory (installName <> "-dist")
    -- A splice can read any file of the package. Other modules don't get
    -- these, so editing a package's other files doesn't compile them.
    spliceInputEntries <- packageFilesEntry "splice-inputs" spliceInputFiles

    -- A directory per module, so editing an included file only compiles
    -- the modules that include it.
    includedFileEntries <- fmap Map.fromList $ for (zip [0 :: Int ..] (Map.toList cppIncludedFiles)) $ \(index, (moduleKey, files)) -> do
      let includedFilesDirectory = buildTop </> "included-files" </> show index
      liftIO $ forM_ files $ \relative -> do
        createDirectoryIfMissing True (takeDirectory (includedFilesDirectory </> relative))
        copyFile (work </> relative) (includedFilesDirectory </> relative)
      inserted <- insert includedFilesDirectory "included-files"
      pure (moduleKey, WorkingDirectoryEntry "." (opaque inserted) "")
    let includedFileEntriesOf module' =
          maybe [] pure (Map.lookup (pathNoExt module', sourceExt module') includedFileEntries)

    plannedPackageDbs <- for plannedDependencies $ \(dependency, registration, _) -> do
      registrationPath <- either fail pure $ parseStorePath (contextText registration)
      pure $ WorkingDirectoryEntry (packageDbOf dependency) (opaque registrationPath) ""
    let installedPackageDb dependency =
          WorkingDirectoryEntry (packageDbOf dependency) (dependencyInstalledUnit dependency) "package.conf.d"
        -- A splice runs code from its imports, so it needs installed
        -- dependencies, not just interfaces.
        moduleInputsOf module'
          | module' `Set.member` modulesWithSplices = ModuleInputs
              { externalInterfaces = []
              , moduleEntries = map installedPackageDb dependencies <> spliceInputEntries <> includedFileEntriesOf module'
              , runsImportedCode = True
              }
          | otherwise = ModuleInputs
              { externalInterfaces = externalInterfacesOf module'
              , moduleEntries =
                  plannedPackageDbs <> map (installedPackageDb . fst) installedDependencies <> includedFileEntriesOf module'
              , runsImportedCode = False
              }

    let options = CompileOptions
          { ghcPath = opaque ghc
          , bashPath = opaque (bash tools)
          , coreutilsPath = opaque (coreutils tools)
          , lndirPath = opaque (lndir tools)
          , buildPlatform = platform
          , moduleCompileCalls = map moduleCompileCall moduleCalls
          , workingDirectory = T.pack workingDirectoryName
          , outputDirectory = outputDirectory
          -- Cabal turns what pkg-config reports into flags with the
          -- libraries' include directories, which are in the closures
          -- of the pkg-config directory lists. The configure arguments
          -- name the include directories of the library outputs.
          , flagInputs = map opaque (pkgConfigDirectoryLists <> systemDependencies <> libraryOutputs)
          , toolPaths = map opaque programInputs
          , workingDirectoryEntries =
              -- Cabal's flags name files of the configured build
              -- directory, so every compile derivation gets it.
              [WorkingDirectoryEntry "dist" (opaque sharedBuildDirectoryObject) ""]
                <> headerEntries
          , allowSubstitutes = False
          }

    moduleDrvs <- writeModuleDerivations (liftIO . T.putStrLn) storeDir remoteStoreOps options work sourcePathOf moduleInputsOf graph lookupVertex
    moduleTree <- writeModuleTreeDerivation storeDir remoteStoreOps options (bad $ installName <> "-modules") moduleDrvs

    -- A source can include any file of the package, so it gets the
    -- skeleton, which has every file but the Haskell modules' contents.
    -- Its ghc call gets the dependencies' include directories, which only
    -- their installed entries have.
    let sourceOptions = options
          { workingDirectoryEntries =
              [ WorkingDirectoryEntry "." (opaque skeleton) skeletonSubpath
              , WorkingDirectoryEntry "dist" (opaque sharedBuildDirectoryObject) ""
              ]
                <> map installedPackageDb dependencies
          }
    sourceDrvs <- for extraSourceCommands $ \(sourceFile, commands) -> do
      sourceDrv <- writeSourceDerivation storeDir remoteStoreOps sourceOptions work sourceFile
        [ SourceCompileCall
            { sourceCompileArguments = callArguments (extraSourceCall command)
            , sourceCompileObjectFile = T.pack (extraSourceObjectFile command)
            }
        | command <- commands
        ]
      liftIO $ T.putStrLn $ "compile " <> T.pack sourceFile <> ": " <> contextText (renderStorePath sourceDrv)
      pure sourceDrv
    sourceObjectTree <-
      if null sourceDrvs
        then pure Nothing
        else Just . builtDerivation <$>
          writeSourceObjectTreeDerivation storeDir remoteStoreOps options (bad $ installName <> "-sources") sourceDrvs

    let installedUnits = map dependencyInstalledUnit dependencies
        compiledModules = builtDerivation moduleTree
    Right installDrv <- insertDerivation remoteStoreOps $
      builderDerivation builders tools installName ValueOutput InstallUnitBuilder
        ( installEnvironment InstallInputs
            { installGhc = ghcText
            -- Linking only checks that the module files exist, so an
            -- edit that leaves the objects alone doesn't link again.
            , installSource = skeletonDirectoryText
            , installConfiguration = TakeConfigured ConfiguredUnit
                { configuredBuildDirectory = renderStorePath configured <> "/dist"
                , configuredConfiguration = renderStorePath configuration
                , installedPackageDatabases = [rendered installed <> "/package.conf.d" | installed <- installedUnits]
                }
            , installCompiledModules = Just (rendered compiledModules, outputDirectory)
            , installCompiledSources = rendered <$> sourceObjectTree
            , installInLibraryBuildType = Just buildType
            , installSetupDependencies = SetupDependencies [] []
            , installBuildTools = map renderStorePath buildTools
            , installPkgConfigDirectoryLists = map renderStorePath pkgConfigDirectoryLists
            , installSystemDependencies = map renderStorePath searchPathDependencies
            , installIsRegistered = isLibrary
            , installName = installName
            }
        )
    registerOutput installDrv out

    when isLibrary $ do
      let unitModules = [module' | module' <- Map.keys moduleDrvs, not (hsBoot module')]
          moduleMapFile = buildTop </> "modules"
          moduleMap = Map.fromList
            [ ( modulePathOf module'
              , ModuleEntry
                  { moduleDerivation = derivation
                  , readWithModule = Set.union
                      (Map.findWithDefault Set.empty module' dependencyInterfaces)
                      (Set.fromList
                        [ InterfaceSource installName (modulePathOf imported) importedDerivation
                        | vertex <- vertices graph
                        , moduleOf vertex == module'
                        , imported <- map moduleOf (reachable graph vertex)
                        , imported /= module'
                        , not (hsBoot imported)
                        , Just importedDerivation <- [Map.lookup imported moduleDrvs]
                        ])
                  }
              )
            | module' <- unitModules
            , Just derivation <- [Map.lookup module' moduleDrvs]
            ]
      liftIO $ T.writeFile moduleMapFile (renderModuleMap moduleMap)
      -- Nix requires an output's store path to be named after the
      -- derivation and the output.
      modules <- insert moduleMapFile (planName <> "-modules")
      registerOutput modules modulesOutput

    pure installDrv

  installDrv <- either (fail . show) pure installDerivationOrError
  T.putStrLn $ "unit plan: " <> contextText (renderStorePath installDrv)

-- | The files in the given include directories of the package that are
-- not Haskell sources. The current directory is the package's.
includeDirectoryFiles :: [FilePath] -> IO [FilePath]
includeDirectoryFiles includeDirectories = fmap concat $ for includeDirectories $ \directory -> do
  exists <- doesDirectoryExist directory
  if exists then nonHaskellFilesBelow directory else pure []

-- | The C headers in the package's include directories.
includeDirectoryHeaders :: [FilePath] -> IO [FilePath]
includeDirectoryHeaders includeDirectories = List.nub . filter ((== ".h") . takeExtension) <$> includeDirectoryFiles includeDirectories

-- | The package's files below the given directory that are not Haskell
-- sources, without build directories and hidden ones.
nonHaskellFilesBelow :: FilePath -> IO [FilePath]
nonHaskellFilesBelow directory = filter (not . isHaskellSource) <$> filesBelow directory
  where
    isHaskellSource file = takeExtension file `elem` [".hs", ".lhs", ".hsc", ".chs", ".x", ".y", ".hs-boot", ".lhs-boot", ".hsig"]
    filesBelow parent = do
      entries <- listDirectory parent
      fmap concat $ for entries $ \entry -> do
        let path = normalise (parent </> entry)
        isDirectory <- doesDirectoryExist path
        if isDirectory
          then if entry `elem` ["dist", "dist-newstyle", "sandstone-dependencies"] || "." `List.isPrefixOf` entry
            then pure []
            else filesBelow path
          else pure [path]

-- | Whether a module's @LANGUAGE@ or @OPTIONS_GHC@ pragmas turn on an
-- extension with splices. This also counts pragmas that GHC ignores or
-- CPP drops, since an extra one only makes the module wait for its
-- dependencies' objects.
sourceEnablesSplices :: Text -> Bool
sourceEnablesSplices source = any enablesSplices (sourcePragmas source)
  where
    enablesSplices (name, contents)
      | name == "language" = any (`elem` ["TemplateHaskell", "QuasiQuotes"]) (T.split isExtensionSeparator contents)
      | name `elem` ["options_ghc", "options"] = any (`elem` ["-XTemplateHaskell", "-XQuasiQuotes"]) (T.words contents)
      | otherwise = False
    isExtensionSeparator character = character == ',' || isSpace character

-- | Each pragma of a source, as its name in lowercase and its contents.
sourcePragmas :: Text -> [(Text, Text)]
sourcePragmas source = case T.breakOn "{-#" source of
  (_, rest)
    | T.null rest -> []
    | otherwise ->
        let (pragma, afterPragma) = T.breakOn "#-}" (T.drop 3 rest)
            (name, contents) = T.break isSpace (T.stripStart pragma)
        in (T.toLower name, contents) : sourcePragmas (T.drop 3 afterPragma)

-- | The files that the package's cabal file states under
-- @extra-source-files@ and @data-files@. Template Haskell can read
-- files at compile time, and a compile derivation has one module's
-- source, so a module with splices needs them.
packageExtraFiles :: FilePath -> IO [FilePath]
packageExtraFiles packageDirectory = do
  entries <- listDirectory packageDirectory
  cabalFile <- case filter (".cabal" `List.isSuffixOf`) entries of
    [one] -> pure one
    found -> fail $ "expected one .cabal file in " <> packageDirectory <> ", found: " <> show found

  let verbosity = mkVerbosity defaultVerbosityHandles silent
  description <-
    packageDescription
      <$> readGenericPackageDescription verbosity (Just (makeSymbolicPath packageDirectory)) (makeSymbolicPath cabalFile)

  let dataDirectory = getSymbolicPath (dataDir description)
      matching directory glob =
        map getSymbolicPath
          <$> matchDirFileGlob verbosity (specVersion description) (Just (makeSymbolicPath directory)) glob

  stated <- concat <$> traverse (matching packageDirectory) (extraSrcFiles description)
  dataFilePaths <-
    map (dataDirectory </>) . concat
      <$> traverse (matching (packageDirectory </> dataDirectory)) (dataFiles description)

  pure $ List.nub $ map normalise $ stated <> dataFilePaths
