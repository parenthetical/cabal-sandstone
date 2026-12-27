-- | The builder of an install derivation: it links a unit and installs
-- it to the derivation's output.
--
-- A unit without a custom @Setup.hs@ is built with the Cabal library
-- that this program is linked with, running the hooks of its build type
-- as cabal-install does. When its modules and other sources come from
-- compile derivations, it takes the configuration of the unit's configure
-- derivation and only links. A unit with a custom @Setup.hs@ is
-- configured and built whole by that @Setup.hs@.
module CabalSandstone.InstallUnit
  ( installUnitBuilder
  , InstallInputs (..)
  , InstallConfiguration (..)
  , ConfiguredUnit (..)
  , SetupDependencies (..)
  , installEnvironment
  , runCabalWithHooks
  , parseBuildType
  , firstProgramDirectories
  , configureArgumentsFor
  , compilerConfigureArguments
  , useProgramsAndSystemDependencies
  , haddockDirectory
  ) where

import Control.Monad (forM_, mfilter, unless, when)
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import Data.Map qualified as Map
import Sandstone.StringContext (ContextText, textWithoutContext)
import Distribution.Pretty (prettyShow)
import Distribution.Client.SetupHooks.CallHooksExe (buildTypeSetupHooks)
import Distribution.PackageDescription (PackageComponents (..), packageComponents)
import Distribution.PackageDescription.Configuration (flattenPackageDescription)
import Distribution.Simple.PackageDescription (readGenericPackageDescription)
import Distribution.Parsec (eitherParsec)
import Distribution.Simple (defaultMainWithSetupHooksArgs)
import Distribution.Simple.Utils (tryFindPackageDesc)
import Distribution.Types.BuildType (BuildType (Simple))
import Distribution.Types.LocalBuildInfo (hostPlatform)
import Distribution.Verbosity (defaultVerbosityHandles)
import Distribution.Simple.BuildPaths qualified as BuildPaths
import Distribution.Simple.Compiler (PackageDBX (GlobalPackageDB, SpecificPackageDB))
import Distribution.Simple.Configure (getPersistBuildConfig, replacePackageDatabases, tryGetPersistBuildConfig, writePersistBuildConfig)
import Distribution.Utils.Path (makeSymbolicPath, relativeSymbolicPath)
import System.Directory
import System.Environment (getEnv, setEnv)
import System.FilePath (takeDirectory, (<.>), (</>))
import System.Process (callProcess)

import CabalSandstone.CompilerDescription (builderVerbosity)
import CabalSandstone.CompilerPrograms
import CabalSandstone.Derivations (argumentLines, fromArgumentLines)
import CabalSandstone.ExtraSourceObjects (readExtraSourceObjects)
import CabalSandstone.SourceFiles (PackageSourceInput, copyPackageSource, packageSourceEnvironment, readPackageSourceInput)
import CabalSandstone.SystemDependencies

-- | What a package's own @Setup.hs@ is compiled against, when it states
-- that with @setup-depends@.
data SetupDependencies = SetupDependencies
  { setupPackageIds :: [Text]
  -- ^ The unit ids of the packages that @Setup.hs@ imports from.
  , setupPackageDatabase :: Maybe ContextText
  -- ^ The package database of the installed packages among those and
  -- the packages that they depend on, which are not the compiler's.
  }

-- | How an install derivation gets Cabal's configuration of the unit.
data InstallConfiguration
  = -- | It configures the unit with these arguments.
    ConfigureWith [ContextText]
  | -- | It takes the configuration from the unit's configure derivation.
    TakeConfigured ConfiguredUnit

-- | A unit that its configure derivation configured against the planned
-- entries of its dependencies.
data ConfiguredUnit = ConfiguredUnit
  { configuredBuildDirectory :: ContextText
  -- ^ The configured @dist@ directory, with the preprocessed and
  -- generated files.
  , configuredConfiguration :: ContextText
  -- ^ The directory with Cabal's configuration file.
  , installedPackageDatabase :: ContextText
  -- ^ The package database of the installed dependencies, which takes
  -- the place of those the unit was configured against.
  }

data InstallInputs = InstallInputs
  { installGhc :: ContextText
  , installSource :: PackageSourceInput
  -- ^ The source directory of the unit's package.
  , installConfiguration :: InstallConfiguration
  , installCompiledModules :: Maybe (ContextText, Text)
  -- ^ For a unit that is built per module: the directory tree with the
  -- objects and interfaces of its modules, and the directory of the
  -- build tree that they belong in. 'Nothing' for a unit that is built
  -- whole.
  , installCompiledSources :: Maybe ContextText
  -- ^ For a unit that is built per module: the index of its extra-source
  -- objects ("CabalSandstone.ExtraSourceObjects").
  , installInLibraryBuildType :: Maybe BuildType
  -- ^ The build type whose hooks the Cabal library runs in-process.
  -- 'Nothing' for a unit with a custom @Setup.hs@.
  , installSetupDependencies :: SetupDependencies
  , installBuildTools :: [ContextText]
  -- ^ The store paths of the installed executables that the unit needs
  -- to be built, such as a preprocessor.
  , installPkgConfigDirectoryLists :: [ContextText]
  -- ^ The files that list the pkg-config directories of the unit's
  -- pkg-config modules.
  , installSystemDependencies :: [ContextText]
  , installIsRegistered :: Bool
  -- ^ Whether the unit is a library, which gets an entry in a package
  -- database.
  , installName :: Text
  , installHaddockArguments :: [ContextText]
  -- ^ The flags and component targets of @Setup haddock@. Empty when the
  -- unit has no haddock targets.
  }

-- | The variables that the builder reads, next to those that every
-- builder gets.
installEnvironment :: InstallInputs -> [(Text, ContextText)]
installEnvironment inputs =
  packageSourceEnvironment "source" (installSource inputs) <>
  [ ("ghc", installGhc inputs)
  , ("configureArguments", argumentLines (case installConfiguration inputs of ConfigureWith arguments -> arguments; TakeConfigured _ -> []))
  , ("configuredBuildDirectory", maybe "" configuredBuildDirectory configuredUnit)
  , ("unitConfiguration", maybe "" configuredConfiguration configuredUnit)
  , ("installedPackageDatabase", maybe "" installedPackageDatabase configuredUnit)
  , ("compiledModules", maybe "" fst (installCompiledModules inputs))
  , ("outputDirectory", maybe "" (textWithoutContext . snd) (installCompiledModules inputs))
  , ("compiledSources", maybe "" id (installCompiledSources inputs))
  , ("inLibraryBuildType", maybe "" (textWithoutContext . T.pack . prettyShow) (installInLibraryBuildType inputs))
  , ("buildTools", argumentLines (installBuildTools inputs))
  , ("pkgConfigDirectoryLists", argumentLines (installPkgConfigDirectoryLists inputs))
  , ("systemDependencies", argumentLines (installSystemDependencies inputs))
  , ("setupPackageIds", argumentLines (map textWithoutContext (setupPackageIds (installSetupDependencies inputs))))
  , ("setupPackageDatabase", maybe "" id (setupPackageDatabase (installSetupDependencies inputs)))
  , ("isRegistered", if installIsRegistered inputs then "1" else "")
  , ("installName", textWithoutContext (installName inputs))
  , ("haddockArguments", argumentLines (installHaddockArguments inputs))
  ]
  where
    configuredUnit = case installConfiguration inputs of
      ConfigureWith _ -> Nothing
      TakeConfigured configured -> Just configured

-- | Cabal writes the prefix into the Paths module before the install
-- derivation's output path is known, so configure gets this same-length
-- prefix and the install derivation replaces it in the installed files.
placeholderPrefix :: Text -> Text
placeholderPrefix name = "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-" <> name

-- | The arguments of a configure call of a unit: those from cabal's
-- plan, then the prefix and the package databases. The builder appends
-- 'compilerConfigureArguments', so they override the plan's compiler.
--
-- -fobject-determinism keeps an object independent of the order in which
-- ghc numbers its internal names. That order changes with parallel
-- ghc --make and with some edits that keep the program the same, and a
-- changed object links its unit again.
configureArgumentsFor
  :: Text
  -- ^ The name of the unit's install derivation.
  -> [ContextText]
  -- ^ The arguments from cabal's plan.
  -> ContextText
  -- ^ The package database of the unit's dependencies.
  -> [ContextText]
configureArgumentsFor name planArguments packageDatabase =
  planArguments
    <> ["--prefix=" <> textWithoutContext (placeholderPrefix name), "--package-db=clear", "--package-db=global"]
    <> ["--package-db=" <> packageDatabase]
    <> ["--ghc-option=-fobject-determinism"]

-- | Configure with the actual executables of the installation, which are
-- target-prefixed for a cross compiler.
compilerConfigureArguments :: CompilerPrograms -> [Text]
compilerConfigureArguments programs =
  [ "--with-ghc=" <> T.pack (compilerGhc programs)
  , "--with-ghc-pkg=" <> T.pack (compilerGhcPkg programs)
  ]

-- | Put the build tools and the programs of the system dependencies on
-- @PATH@, after the given directories, and set the variables that make
-- @pkg-config@ and the C compiler find the unit's pkg-config modules and
-- the system dependencies.
useProgramsAndSystemDependencies
  :: [Text]
  -> [Text]
  -> [Text]
  -- ^ The files that list the pkg-config directories.
  -> [Text]
  -> IO ()
useProgramsAndSystemDependencies firstDirectories buildTools pkgConfigDirectoryLists systemDependencies = do
  pkgConfigDirectories <- concatMap fromArgumentLines <$> traverse (T.readFile . T.unpack) pkgConfigDirectoryLists
  setEnv "PATH" $ T.unpack $ T.intercalate ":" $
    firstDirectories <> programDirectories (buildTools <> systemDependencies)
  forM_ (searchPathVariables pkgConfigDirectories systemDependencies) $ \(variable, value) ->
    setEnv (T.unpack variable) (T.unpack value)

-- | Run a command of the Cabal library on the package in the current
-- directory, with the hooks that cabal-install uses for a build type when
-- it doesn't compile the package's Setup.hs.
runCabalWithHooks :: BuildType -> [Text] -> IO ()
runCabalWithHooks buildType =
  defaultMainWithSetupHooksArgs
    (buildTypeSetupHooks builderVerbosity Nothing (makeSymbolicPath "dist") buildType)
    defaultVerbosityHandles
    . map T.unpack

parseBuildType :: String -> IO BuildType
parseBuildType = either fail pure . eitherParsec

-- | The directories that come first on PATH: coreutils, and the programs
-- that ./configure scripts run unless the build type is Simple. Cabal runs
-- such a script for build-type Configure, and a custom Setup.hs can too.
firstProgramDirectories :: Text -> Text -> Maybe BuildType -> [Text]
firstProgramDirectories coreutils configureScriptTools buildType =
  (coreutils <> "/bin") : [configureScriptTools <> "/bin" | buildType /= Just Simple]

defaultSetupScript :: String
defaultSetupScript = "import Distribution.Simple\nmain = defaultMain\n"

installUnitBuilder :: IO ()
installUnitBuilder = do
  ghc <- getEnv "ghc"
  source <- readPackageSourceInput "source"
  configureArguments <- fromArgumentLines . T.pack <$> getEnv "configureArguments"
  configuredBuildDirectoryPath <- getEnv "configuredBuildDirectory"
  unitConfigurationPath <- getEnv "unitConfiguration"
  installedPackageDatabasePath <- getEnv "installedPackageDatabase"
  compiledModules <- getEnv "compiledModules"
  compiledSources <- getEnv "compiledSources"
  inLibraryBuildType <- traverse parseBuildType . mfilter (not . null) . Just =<< getEnv "inLibraryBuildType"
  outputDirectory <- getEnv "outputDirectory"
  buildTools <- fromArgumentLines . T.pack <$> getEnv "buildTools"
  pkgConfigDirectoryLists <- fromArgumentLines . T.pack <$> getEnv "pkgConfigDirectoryLists"
  systemDependencies <- fromArgumentLines . T.pack <$> getEnv "systemDependencies"
  coreutils <- T.pack <$> getEnv "coreutils"
  configureScriptTools <- T.pack <$> getEnv "configureScriptTools"
  setupPackageIdArguments <- fromArgumentLines . T.pack <$> getEnv "setupPackageIds"
  setupPackageDatabasePath <- getEnv "setupPackageDatabase"
  isRegistered <- not . null <$> getEnv "isRegistered"
  name <- T.pack <$> getEnv "installName"
  haddockArguments <- fromArgumentLines . T.pack <$> getEnv "haddockArguments"
  outputPath <- getEnv "out"
  buildTop <- getEnv "NIX_BUILD_TOP"
  compilerPrograms <- findCompilerPrograms ghc

  let work = buildTop </> "work"
      destination = buildTop </> "destination"
      registration = buildTop </> "package-registration"
      prefix = T.unpack (placeholderPrefix name)
      isBuiltPerModule = not (null compiledModules)

  useProgramsAndSystemDependencies
    (firstProgramDirectories coreutils configureScriptTools inLibraryBuildType)
    buildTools pkgConfigDirectoryLists systemDependencies
  copyPackageSource source work
  setCurrentDirectory work

  runSetup <- case inLibraryBuildType of
    Just buildType -> pure (runCabalWithHooks buildType)
    Nothing -> do
      hasSetup <- (||) <$> doesFileExist "Setup.hs" <*> doesFileExist "Setup.lhs"
      unless hasSetup $ writeFile "Setup.hs" defaultSetupScript
      setupSource <- (\isLiterate -> if isLiterate then "Setup.lhs" else "Setup.hs") <$> doesFileExist "Setup.lhs"
      -- A Setup.hs with setup-depends sees those packages only, as it
      -- does when cabal compiles it.
      let setupPackageArguments
            | null setupPackageIdArguments = []
            | otherwise =
                ["-hide-all-packages"]
                  <> concat [["-package-db", setupPackageDatabasePath] | not (null setupPackageDatabasePath)]
                  <> concat [["-package-id", T.unpack packageId] | packageId <- setupPackageIdArguments]
          setupExecutable = buildTop </> "Setup"
      callProcess (compilerGhc compilerPrograms) $
        ["--make", "-outputdir", buildTop </> "setup-objects", "-o", setupExecutable, setupSource]
          <> setupPackageArguments
      pure (callProcess setupExecutable . map T.unpack)

  if null unitConfigurationPath
    then runSetup ("configure" : configureArguments <> systemDependencyConfigureArguments systemDependencies <> compilerConfigureArguments compilerPrograms)
    else takeConfiguredUnit configuredBuildDirectoryPath unitConfigurationPath installedPackageDatabasePath
  when isBuiltPerModule $ do
    createDirectoryIfMissing True outputDirectory
    callProcess "cp" ["-r", "--no-preserve=mode", compiledModules </> ".", outputDirectory </> "."]
  unless (null compiledSources) $ do
    extraSourceObjects <- readExtraSourceObjects compiledSources
    forM_ extraSourceObjects $ \(objectPath, objectFile) -> do
      createDirectoryIfMissing True (takeDirectory objectPath)
      callProcess "cp" ["--no-preserve=mode", objectFile, objectPath]
  runSetup $
    ["build"]
      <> (if isBuiltPerModule then ["--haskell-modules-are-built", "--extra-sources-are-built"] else [])
  unless (null haddockArguments) $
    runSetup ("haddock" : haddockArguments)
  runSetup ["copy", "--destdir=" <> T.pack destination]

  createDirectoryIfMissing True outputPath
  hasInstalledFiles <- doesDirectoryExist (destination <> prefix)
  when hasInstalledFiles $
    callProcess "cp" ["-r", destination <> prefix </> ".", outputPath </> "."]
  copyTestAndBenchmarkExecutables outputPath
  let configurationOutput = outputPath </> "configuration"
  createDirectoryIfMissing True configurationOutput
  copyFile "dist/setup-config" (configurationOutput </> "setup-config")

  when isRegistered $ do
    runSetup ["register", "--gen-pkg-config=" <> T.pack registration]
    let packageDb = outputPath </> "package.conf.d"
    createDirectoryIfMissing True packageDb
    -- Cabal writes a directory of entries for a package with more than
    -- one library.
    isDirectory <- doesDirectoryExist registration
    if isDirectory
      then do
        entries <- listDirectory registration
        forM_ entries $ \entry -> copyFile (registration </> entry) (packageDb </> entry)
      else copyFile registration (packageDb </> T.unpack name <> ".conf")

  -- In Cabal's layout, which cabal haddock presents. Setup copy installs
  -- only a library's documentation.
  unless (null haddockArguments) $ do
    createDirectoryIfMissing True (outputPath </> "share" </> "doc")
    callProcess "cp" ["-r", "--no-preserve=mode", "dist" </> "doc" </> "html", outputPath </> haddockDirectory]
  -- A unit built whole has no repl call, so its repl copies this tree and
  -- runs Setup repl on it.
  unless isBuiltPerModule $
    callProcess "cp" ["-r", "--no-preserve=mode", "dist", outputPath </> "build"]
  replaceInFiles (T.encodeUtf8 (T.pack prefix)) (T.encodeUtf8 (T.pack outputPath)) outputPath

-- | The directory of an install output with the unit's documentation.
haddockDirectory :: FilePath
haddockDirectory = "share" </> "doc" </> "html"

-- | Put the configure derivation's build directory and configuration in
-- place, with the installed dependencies' package database instead of
-- the planned entries that the unit was configured against. Cabal checks
-- that the databases have the same units.
takeConfiguredUnit :: FilePath -> FilePath -> FilePath -> IO ()
takeConfiguredUnit buildDirectory configurationDirectory packageDatabase = do
  callProcess "cp" ["-rT", "--no-preserve=mode", buildDirectory, "dist"]
  configured <- getPersistBuildConfig Nothing (makeSymbolicPath configurationDirectory)
  withInstalledDependencies <-
    replacePackageDatabases builderVerbosity
      [GlobalPackageDB, SpecificPackageDB (makeSymbolicPath packageDatabase)]
      configured
  -- Written after the package's files, so that Cabal doesn't find the
  -- .cabal file newer than the configuration and configure again.
  writePersistBuildConfig Nothing (makeSymbolicPath "dist") withInstalledDependencies

-- | @Setup copy@ doesn't install test suites and benchmarks, so copy their
-- executables to @bin@. A detailed test suite runs a stub executable. Read the
-- package description for their names. An older Setup can write setup-config
-- with an incompatible Cabal, so retain the native extension default when it
-- can't be read for the target platform.
copyTestAndBenchmarkExecutables :: FilePath -> IO ()
copyTestAndBenchmarkExecutables outputPath = do
  configured <- tryGetPersistBuildConfig Nothing (makeSymbolicPath "dist")
  let extension = either (const "") (BuildPaths.exeExtension . hostPlatform) configured
  packageFile <- tryFindPackageDesc builderVerbosity Nothing
  package <- readGenericPackageDescription builderVerbosity Nothing (relativeSymbolicPath packageFile)
  let packageDescription = flattenPackageDescription package
      components = packageComponents packageDescription
      executableNames =
        concat
          [ [name, name <> "Stub"]
          | testName <- Map.keys (testSuites components)
          , let name = prettyShow testName
          ]
          ++ [prettyShow benchmarkName | benchmarkName <- Map.keys (benchmarks components)]
  forM_ executableNames $ \name -> do
    let built = "dist" </> "build" </> name </> name <.> extension
    exists <- doesFileExist built
    when exists $ do
      createDirectoryIfMissing True (outputPath </> "bin")
      callProcess "cp" [built, outputPath </> "bin" </> name <.> extension]

-- | Replace every occurrence of a byte string in the regular files of
-- a directory tree. The replacement has the same length, so offsets in
-- binary files stay valid.
replaceInFiles :: BS.ByteString -> BS.ByteString -> FilePath -> IO ()
replaceInFiles old new directory = do
  entries <- listDirectory directory
  forM_ entries $ \entry -> do
    let path = directory </> entry
    isLink <- pathIsSymbolicLink path
    isDirectory <- doesDirectoryExist path
    if isLink
      then pure ()
      else if isDirectory
        then replaceInFiles old new path
        else do
          contents <- BS.readFile path
          let replaced = replaceAll contents
          when (replaced /= contents) $ do
            permissions <- getPermissions path
            setPermissions path (setOwnerWritable True permissions)
            BS.writeFile path replaced
            setPermissions path permissions
  where
    replaceAll contents =
      let (before, match) = BS.breakSubstring old contents
      in if BS.null match
        then before
        else before <> new <> replaceAll (BS.drop (BS.length old) match)
