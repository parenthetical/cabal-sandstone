-- | The builder of a unit plan derivation, for one unit of cabal's
-- plan: a component of a package, or a whole package. Its output is a
-- derivation that installs the unit from per-module compile derivations.
--
-- A library unit's plan derivation also writes a package database entry
-- and a module map before the library is built, so dependent units
-- don't wait for it.
module CabalSandstone.UnitPlan
  ( unitPlanBuilder
  , unitPlanEnvironment
  , DependencyUnit (..)
  , SetupDependencies (..)
  ) where

import Control.Monad (forM_, unless)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString qualified as BS
import Data.Graph (reachable, vertices)
import Data.List qualified as List
import Data.List.NonEmpty qualified as NEL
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
import Data.Vector qualified as V
import Distribution.PackageDescription (PackageDescription (dataDir, dataFiles, extraSrcFiles, specVersion), packageDescription)
import Distribution.Simple.Glob (matchDirFileGlob)
import Distribution.Simple.PackageDescription (readGenericPackageDescription)
import Distribution.Utils.Path (getSymbolicPath, makeSymbolicPath)
import Distribution.Verbosity (defaultVerbosityHandles, mkVerbosity, silent)
import System.Directory
import System.Environment (getEnv, setEnv)
import System.Exit (ExitCode)
import System.FilePath (normalise, takeDirectory, takeExtension, (</>))
import System.Nix.Derivation
import System.Nix.Placeholder
import System.Nix.StorePath
import System.Process hiding (env)

import Sandstone.CompileModules hiding (compileDerivation)
import Sandstone.GhcMakefile.Graph
import Sandstone.GhcMakefile.Parse
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, out, outputsFromList)

import CabalSandstone.Derivations
import CabalSandstone.GhcArguments
import CabalSandstone.ModuleMap
import CabalSandstone.SystemDependencies
import CabalSandstone.Tools

-- | A library unit that the unit depends on, directly or not.
data DependencyUnit = DependencyUnit
  { dependencyName :: Text
  , dependencyRegistrationPath :: Text
  , dependencyModuleMapPath :: Text
  , dependencyPlan :: StorePath
  -- ^ The plan derivation itself, whose output's output is the
  -- installed library.
  }

-- | The variables that the builder reads, next to those that every
-- builder gets.
unitPlanEnvironment
  :: Text
  -- ^ The store path of @ghc@.
  -> Text
  -- ^ The store path of the source directory of the unit's package.
  -> [Text]
  -- ^ The arguments of @Setup configure@ from cabal's plan, without the
  -- compiler, the package databases and the install directories.
  -> [DependencyUnit]
  -> [Text]
  -- ^ The store paths of the installed executables that the unit needs
  -- to be built, such as a preprocessor.
  -> [Text]
  -- ^ The store paths of the project's system dependencies.
  -> SetupDependencies
  -> Maybe Text
  -- ^ For a library: the fields of its package database entry that the
  -- plan states, which are all but its modules.
  -> [(Text, Text)]
unitPlanEnvironment ghc source configureArguments dependencies buildTools systemDependencies setupDependencies registrationFields =
  [ ("ghc", ghc)
  , ("source", source)
  , ("configureArguments", argumentLines configureArguments)
  , ( "dependencyUnits"
    , argumentLines
        [ T.intercalate "\t"
            [ dependencyName dependency
            , dependencyRegistrationPath dependency
            , dependencyModuleMapPath dependency
            , renderStorePath (dependencyPlan dependency)
            ]
        | dependency <- dependencies
        ]
    )
  , ("buildTools", argumentLines buildTools)
  , ("systemDependencies", argumentLines systemDependencies)
  , ("setupPackageIds", argumentLines (setupPackageIds setupDependencies))
  , ("setupPackageDbs", argumentLines (setupInstalledPackages setupDependencies))
  , ("registrationFields", maybe "" id registrationFields)
  ]

-- | What a package's own @Setup.hs@ is compiled against, when it states
-- that with @setup-depends@.
data SetupDependencies = SetupDependencies
  { setupPackageIds :: [Text]
  -- ^ The unit ids of the packages that @Setup.hs@ imports from.
  , setupInstalledPackages :: [Text]
  -- ^ The store paths of the installed packages among those and the
  -- packages that they depend on, which are not the compiler's.
  }

parseDependencyUnit :: Text -> Either String DependencyUnit
parseDependencyUnit line = case T.splitOn "\t" line of
  [name, registration, modules, plan] -> DependencyUnit name registration modules <$> parseStorePath plan
  _ -> Left $ "not a dependency unit: " <> T.unpack line

defaultSetupScript :: String
defaultSetupScript = "import Distribution.Simple\nmain = defaultMain\n"

unitPlanBuilder :: IO ()
unitPlanBuilder = do
  let storePathFromEnvironment variable = either fail pure . parseStorePath . T.pack =<< getEnv variable

  ghc <- storePathFromEnvironment "ghc"
  -- A package of a repository can be in a directory of the store
  -- object with the repository's source.
  sourceDirectory <- T.pack <$> getEnv "source"
  source <- either fail pure (storeObjectOf sourceDirectory)
  tools <- toolsFromEnvironment id
  platform <- T.pack <$> getEnv "system"
  planName <- T.pack <$> getEnv "name"
  installName <- case T.stripSuffix ".drv" planName of
    Nothing -> fail $ "the name of a unit plan derivation must end in .drv, because its output is a derivation: " <> show planName
    Just name -> pure name
  buildTop <- getEnv "NIX_BUILD_TOP"
  planConfigureArguments <- fromArgumentLines . T.pack <$> getEnv "configureArguments"
  dependencies <- either fail pure . traverse parseDependencyUnit . fromArgumentLines . T.pack =<< getEnv "dependencyUnits"
  registrationFields <- T.pack <$> getEnv "registrationFields"
  buildTools <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "buildTools"
  systemDependencies <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "systemDependencies"
  setupPackageIdArguments <- fromArgumentLines . T.pack <$> getEnv "setupPackageIds"
  setupInstalled <- fromArgumentLines . T.pack <$> getEnv "setupPackageDbs"
  let isRegistered = not (T.null registrationFields)

  dependencyMaps <- fmap Map.fromList $ for dependencies $ \dependency -> do
    text <- T.readFile (T.unpack (dependencyModuleMapPath dependency))
    moduleMap <- either fail pure (parseModuleMap text)
    pure (dependencyName dependency, moduleMap)

  let ghcBin = T.unpack (renderStorePath ghc) </> "bin"
      bashExecutable = T.unpack (renderStorePath (bash tools)) </> "bin/bash"
      workingDirectoryName = "work"
      work = buildTop </> workingDirectoryName
      setupExecutable = buildTop </> "Setup"
      capturedArguments = buildTop </> "ghc-arguments"
      shimDirectory = buildTop </> "ghc-shim"
      shim = shimDirectory </> "ghc"
      configuredTree = buildTop </> "configured-dist"
      extraFilesTree = buildTop </> "extra-files"
      packageDbOf dependency = dependencyDirectory (dependencyName dependency) <> "/package.conf.d"
      -- The install derivation's output path isn't known when the plan
      -- configures, so both Setup configure calls use this placeholder
      -- of the same length, and the install derivation replaces it in
      -- the installed files.
      placeholderPrefix = "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-" <> installName
      -- The plan's and the install derivation's Setup configure get the
      -- same arguments, so they compute the same @ghc@ flags.
      configureArgumentsWith packageDbs =
        planConfigureArguments
          <> ["--prefix=" <> placeholderPrefix, "--package-db=clear", "--package-db=global"]
          <> map ("--package-db=" <>) packageDbs

  callProcess "cp" ["-r", "--no-preserve=mode", T.unpack sourceDirectory, work]

  -- Setup runs preprocessors, and ghc runs the programs that a module
  -- names with -pgmF.
  let programInputs = buildTools <> systemDependencies
      searchPath = T.intercalate ":" $ map (<> "/bin") $
        renderStorePath (coreutils tools) : map renderStorePath programInputs
      systemVariables = searchPathVariables (map renderStorePath systemDependencies)
  setEnv "PATH" (T.unpack searchPath)
  forM_ systemVariables $ \(variable, value) -> setEnv (T.unpack variable) (T.unpack value)

  -- A dependency is not built yet. Its entry in a package database
  -- lets Cabal configure against it, and an empty file for each of its
  -- interfaces lets @ghc -M@ find its modules.
  forM_ dependencies $ \dependency -> do
    let packageDb = work </> T.unpack (packageDbOf dependency)
        interfaces = work </> T.unpack (interfaceDirectoryOf (dependencyName dependency))
    createDirectoryIfMissing True (takeDirectory packageDb)
    callProcess "cp" ["-r", "--no-preserve=mode", T.unpack (dependencyRegistrationPath dependency), packageDb]
    forM_ (maybe [] Map.keys (Map.lookup (dependencyName dependency) dependencyMaps)) $ \path ->
      forM_ ["hi", "dyn_hi"] $ \extension -> do
        let interfaceFile = interfaces </> T.unpack path <> "." <> extension
        createDirectoryIfMissing True (takeDirectory interfaceFile)
        writeFile interfaceFile ""

  -- The shim records the arguments of the first @ghc --make@ call and
  -- fails, which stops @Setup build@ before it compiles anything.
  createDirectory shimDirectory
  writeFile shim $ unlines
    [ "#!" <> bashExecutable
    , "for argument in \"$@\"; do"
    , "  if [ \"$argument\" = --make ]; then"
    , "    for recorded in \"$@\"; do printf '%s\\0' \"$recorded\"; done > " <> capturedArguments
    , "    exit 1"
    , "  fi"
    , "done"
    , "exec " <> ghcBin </> "ghc" <> " \"$@\""
    ]
  setPermissions shim . setOwnerExecutable True =<< getPermissions shim

  (graph, lookupVertex, moduleFlags, sourceFiles, outputDirectory, extraFiles, packageImports) <- withCurrentDirectory work $ do
    hasSetup <- (||) <$> doesFileExist "Setup.hs" <*> doesFileExist "Setup.lhs"
    unless hasSetup $ writeFile "Setup.hs" defaultSetupScript
    setupSource <- (\isLiterate -> if isLiterate then "Setup.lhs" else "Setup.hs") <$> doesFileExist "Setup.lhs"
    -- A Setup.hs with setup-depends sees those packages only, as it
    -- does when cabal compiles it.
    let setupPackageArguments
          | null setupPackageIdArguments = []
          | otherwise =
              ["-hide-all-packages"]
                <> concat [["-package-db", T.unpack installed </> "package.conf.d"] | installed <- setupInstalled]
                <> concat [["-package-id", T.unpack packageId] | packageId <- setupPackageIdArguments]
    callProcess (ghcBin </> "ghc") $
      ["--make", "-outputdir", buildTop </> "setup-objects", "-o", setupExecutable, setupSource]
        <> setupPackageArguments

    -- The plan's arguments name the compiler too, and the last one
    -- counts.
    callProcess setupExecutable $
      ["configure"]
        <> map T.unpack (configureArgumentsWith (map packageDbOf dependencies))
        <> [ "--with-ghc=" <> shim
           , "--with-ghc-pkg=" <> ghcBin </> "ghc-pkg"
           ]

    (_, _, _, buildProcess) <- createProcess (proc setupExecutable ["build"])
    buildExit <- waitForProcess buildProcess
    captured <- doesFileExist capturedArguments
    unless captured $
      fail $ "Setup build stopped before it called ghc --make, with " <> show (buildExit :: ExitCode)

    recordedArguments <- map T.decodeUtf8 . filter (not . BS.null) . BS.split 0 <$> BS.readFile capturedArguments
    let flags = dropParallelFlags $ List.delete "--make" recordedArguments
        outputDirectory = outputDirectoryOf flags

    callProcess (ghcBin </> "ghc") $
      ["-M", "-include-pkg-deps", "-dep-makefile", buildTop </> "module-graph.mk"] <> map T.unpack flags

    (unitMakefile, packageImports) <- splitPackageImports <$> T.readFile (buildTop </> "module-graph.mk")
    let (makefile, sourceFiles) = remapMakefile outputDirectory unitMakefile
    (graph, lookupVertex) <- case parseMakefile makefile of
      Failure errors -> fail $ show errors
      Success parsed -> pure parsed

    let moduleNames = dottedName . (\(module', _, _) -> module') . lookupVertex <$> vertices graph
    statedFiles <- packageExtraFiles work
    includedFiles <- includeDirectoryFiles flags
    let extraFiles = List.nub (statedFiles <> includedFiles)
    -- Cabal names an executable's main module by its source file.
    let sourceFileArguments = map T.pack (Map.elems sourceFiles)
        isTarget flag = flag `elem` moduleNames || flag `elem` sourceFileArguments
    pure (graph, lookupVertex, filter (not . isTarget) flags, sourceFiles, outputDirectory, extraFiles, packageImports)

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

  -- What each module imports from the dependencies itself.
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

  let unitHasSplices = any (`elem` moduleFlags) ["-XTemplateHaskell", "-XQuasiQuotes"]
  modulesWithSplices <- fmap (Set.fromList . concat) $ for (map moduleOf (vertices graph)) $ \module' -> do
    source <- T.decodeUtf8Lenient <$> BS.readFile (work </> sourcePathOf module')
    pure [module' | unitHasSplices || sourceEnablesSplices source]

  -- A dynamically linked ghc loads dynamic objects for splices, and
  -- Cabal doesn't build them for executables.
  let dynamicObjectFlags
        | Set.null modulesWithSplices || any (`elem` moduleFlags) ["-dynamic-too", "-dynamic"] = []
        | otherwise = ["-dynamic-too", "-dynosuf", "dyn_o", "-dynhisuf", "dyn_hi"]

  socketPath <- builderSocketPath
  installDerivationOrError <- runBuilderRpc socketPath $ do
    let insert path name = do
          Right inserted <- insertFileFromPath remoteStoreOps path name
          pure inserted

    -- Cabal's flags name files of the configured tree, such as its
    -- generated modules and headers, so every compile derivation gets
    -- the tree. The configuration itself is left out: it names the shim
    -- and is not read by @ghc@.
    liftIO $ do
      callProcess "cp" ["-r", "--no-preserve=mode", work </> "dist", configuredTree]
      removePathForcibly (configuredTree </> "setup-config")
      removePathForcibly (configuredTree </> "cache")
    configuredTreePath <- insert configuredTree "configured-dist"

    -- One directory with all of them, so that a compile derivation
    -- copies them with one command. A package can state thousands.
    extraFileEntries <-
      if null extraFiles
        then pure []
        else do
          liftIO $ forM_ extraFiles $ \relative -> do
            createDirectoryIfMissing True (takeDirectory (extraFilesTree </> relative))
            copyFile (work </> relative) (extraFilesTree </> relative)
          inserted <- insert extraFilesTree "extra-files"
          pure [WorkingDirectoryEntry "." (opaque inserted) ""]

    stubPackageDbs <- for dependencies $ \dependency -> do
      registration <- either fail pure $ parseStorePath (dependencyRegistrationPath dependency)
      pure $ WorkingDirectoryEntry (packageDbOf dependency) (opaque registration) ""
    let installedOf = built . builtDerivation . dependencyPlan
        installedPackageDbEntries =
          [ WorkingDirectoryEntry (packageDbOf dependency) (installedOf dependency) "package.conf.d"
          | dependency <- dependencies
          ]
        -- A splice runs code from its imports, so it needs installed
        -- dependencies, not just interfaces.
        moduleInputsOf module'
          | module' `Set.member` modulesWithSplices = ModuleInputs
              { externalInterfaces = []
              , moduleEntries = installedPackageDbEntries
              , runsImportedCode = True
              }
          | otherwise = ModuleInputs
              { externalInterfaces = externalInterfacesOf module'
              , moduleEntries = stubPackageDbs
              , runsImportedCode = False
              }

    interfaceNormalizer <- writeInterfaceNormalizerDerivation storeDir remoteStoreOps
      (opaque ghc) (opaque (bash tools)) (opaque (coreutils tools)) platform

    let options = CompileOptions
          { ghcPath = opaque ghc
          , bashPath = opaque (bash tools)
          , coreutilsPath = opaque (coreutils tools)
          , lndirPath = opaque (lndir tools)
          , buildPlatform = platform
          , ghcFlags = moduleFlags <> dynamicObjectFlags
          , workingDirectory = T.pack workingDirectoryName
          , outputDirectory = outputDirectory
          -- Cabal turns what pkg-config reports into flags with the
          -- libraries' include directories.
          , flagInputs = map opaque systemDependencies
          , toolPaths = map opaque programInputs
          , workingDirectoryEntries =
              [WorkingDirectoryEntry "dist" (opaque configuredTreePath) ""]
                <> extraFileEntries
          , interfaceNormalizer = builtDerivation interfaceNormalizer
          }

    moduleDrvs <- writeModuleDerivations (liftIO . T.putStrLn) storeDir remoteStoreOps options work sourcePathOf moduleInputsOf graph lookupVertex
    moduleTree <- writeModuleTreeDerivation storeDir remoteStoreOps options (bad $ installName <> "-modules") moduleDrvs
    setup <- insert setupExecutable "Setup"

    -- The installed dependencies, for linking and for the files that
    -- the unit installs.
    let installedDependencies = map installedOf dependencies
        installedPackageDbs = map (\installed -> rendered installed <> "/package.conf.d") installedDependencies
        ghcText = renderStorePath ghc
        setupText = renderStorePath setup
    Right installDrv <- insertDerivation remoteStoreOps $ Derivation
      { name = bad installName
      , outputs = outputsFromList [out]
      , inputs = foldMap derivationInputsFromSingleDerivedPath $
          [ opaque source
          , opaque ghc
          , opaque setup
          , opaque (bash tools)
          , opaque (coreutils tools)
          , opaque (sed tools)
          , builtDerivation moduleTree
          ]
          <> installedDependencies
          <> map opaque programInputs
      , platform = platform
      , builder = renderStorePath (bash tools) <> "/bin/bash"
      , args = V.fromList
          [ "-c"
          , T.intercalate ";" $
            [ "set -eu"
            , "cp -r --no-preserve=mode " <> shellQuote sourceDirectory <> " " <> T.pack workingDirectoryName
            , "cd " <> T.pack workingDirectoryName
            , T.unwords $
                [setupText, "configure"]
                  <> map shellQuote (configureArgumentsWith installedPackageDbs)
                  <> [ "--with-ghc=" <> ghcText <> "/bin/ghc"
                     , "--with-ghc-pkg=" <> ghcText <> "/bin/ghc-pkg"
                     ]
            , "mkdir -p " <> shellQuote outputDirectory
            -- ghc compiles a module again when its dynamic object is older
            -- than its object, so the copies keep the store's timestamps,
            -- which are all equal.
            , "cp -r --no-preserve=mode --preserve=timestamps " <> rendered (builtDerivation moduleTree) <> "/. " <> shellQuote outputDirectory <> "/"
            , setupText <> " build"
            , setupText <> " copy --destdir=\"$NIX_BUILD_TOP/destination\""
            , "mkdir -p \"$out\""
            , "if [ -d \"$NIX_BUILD_TOP/destination" <> placeholderPrefix <> "\" ]; then cp -r \"$NIX_BUILD_TOP/destination" <> placeholderPrefix <> "/.\" \"$out/\"; fi"
            ]
            <> (if isRegistered
                  then
                    [ setupText <> " register --gen-pkg-config=\"$NIX_BUILD_TOP/package-registration\""
                    , "mkdir -p $out/package.conf.d"
                    , "if [ -d \"$NIX_BUILD_TOP/package-registration\" ]; then cp \"$NIX_BUILD_TOP\"/package-registration/* $out/package.conf.d/; else cp \"$NIX_BUILD_TOP/package-registration\" $out/package.conf.d/" <> installName <> ".conf; fi"
                    ]
                  else [])
            <> [ "shopt -s globstar nullglob dotglob"
               , "for installed in \"$out\"/**; do if [ -f \"$installed\" ] && [ ! -L \"$installed\" ]; then sed -i \"s|" <> placeholderPrefix <> "|$out|g\" \"$installed\"; fi; done"
               ]
            <> [ghcText <> "/bin/ghc-pkg recache --package-db=$out/package.conf.d" | isRegistered]
          ]
      , env = Map.fromList $
          [ ("out", renderPlaceholder $ createPlaceholder out)
          , ("PATH", searchPath <> ":" <> renderStorePath (sed tools) <> "/bin")
          , ("LANG", "C.UTF-8")
          -- sed replaces bytes in binary files too.
          , ("LC_ALL", "C")
          ]
            <> systemVariables
      }
    registerOutput installDrv out

    if isRegistered
      then do
        let unitModules = [module' | module' <- Map.keys moduleDrvs, not (hsBoot module')]
            registrationDirectory = buildTop </> "registration"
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
        liftIO $ do
          createDirectory registrationDirectory
          T.writeFile (registrationDirectory </> T.unpack installName <> ".conf") $ T.unlines
            [ T.stripEnd registrationFields
            , "exposed: True"
            , "exposed-modules: " <> T.unwords (map dottedName unitModules)
            -- The directory next to the package database, where a
            -- compile derivation links the interfaces that it needs.
            , "import-dirs: ${pkgroot}/interfaces"
            ]
          callProcess (ghcBin </> "ghc-pkg") ["recache", "--package-db=" <> registrationDirectory]
          T.writeFile moduleMapFile (renderModuleMap moduleMap)
        -- Nix requires an output's store path to be named after the
        -- derivation and the output.
        registration <- insert registrationDirectory (planName <> "-registration")
        modules <- insert moduleMapFile (planName <> "-modules")
        registerOutput registration registrationOutput
        registerOutput modules modulesOutput
      else pure ()

    pure installDrv

  installDrv <- either (fail . show) pure installDerivationOrError
  T.putStrLn $ "unit plan: " <> renderStorePath installDrv

-- | The files in the package's include directories that are not
-- Haskell sources, such as the headers that a module includes with
-- CPP. The current directory is the package's.
includeDirectoryFiles :: [Text] -> IO [FilePath]
includeDirectoryFiles flags = fmap concat $ for includeDirectories $ \directory -> do
  exists <- doesDirectoryExist directory
  if exists then filter (not . isHaskellSource) <$> filesBelow directory else pure []
  where
    includeDirectories =
      [ directory
      | flag <- flags
      , Just directory <- [T.unpack <$> T.stripPrefix "-I" flag]
      , not (null directory)
      , not ("/" `List.isPrefixOf` directory)
      , not ("dist" `List.isPrefixOf` directory)
      ]
    isHaskellSource file = takeExtension file `elem` [".hs", ".lhs", ".hsc", ".chs", ".x", ".y", ".hs-boot", ".lhs-boot", ".hsig"]
    filesBelow directory = do
      entries <- listDirectory directory
      fmap concat $ for entries $ \entry -> do
        let path = normalise (directory </> entry)
        isDirectory <- doesDirectoryExist path
        if isDirectory
          then if entry `elem` ["dist", "dist-newstyle", "sandstone-dependencies"] || "." `List.isPrefixOf` entry
            then pure []
            else filesBelow path
          else pure [path]

-- | Whether a module's @LANGUAGE@ pragmas turn on an extension with
-- splices. @TemplateHaskellQuotes@ has quotes only.
sourceEnablesSplices :: Text -> Bool
sourceEnablesSplices source = any enables (filter ("LANGUAGE" `T.isInfixOf`) (T.lines source))
  where
    enables line =
      let withoutQuotesOnly = T.replace "TemplateHaskellQuotes" "" line
      in "TemplateHaskell" `T.isInfixOf` withoutQuotesOnly || "QuasiQuotes" `T.isInfixOf` line

dottedName :: Module -> Text
dottedName = T.intercalate "." . NEL.toList . moduleName

-- | The files that the package's cabal file states under
-- @extra-source-files@ and @data-files@. Template Haskell can read
-- files at compile time, and a compile derivation has one module's
-- source, so these go into every compile derivation.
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
