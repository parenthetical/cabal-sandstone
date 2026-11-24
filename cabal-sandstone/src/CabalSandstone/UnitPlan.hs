-- | The builder of a unit plan derivation, for one unit of cabal's
-- plan: a component of a package, or a whole package. Its output is a
-- derivation that installs the unit from per-module compile derivations.
module CabalSandstone.UnitPlan
  ( unitPlanBuilder
  , unitPlanEnvironment
  ) where

import Control.Monad (unless)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString qualified as BS
import Data.Graph (vertices)
import Data.List qualified as List
import Data.List.NonEmpty qualified as NEL
import Data.Map qualified as Map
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
import System.Environment (getEnv)
import System.Exit (ExitCode)
import System.FilePath (normalise, takeFileName, (</>))
import System.Nix.Derivation
import System.Nix.Placeholder
import System.Nix.StorePath
import System.Process hiding (env)

import Sandstone.CompileModules
import Sandstone.GhcMakefile.Graph
import Sandstone.GhcMakefile.Parse
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, out, outputsFromList)

import CabalSandstone.Derivations (argumentLines, built, fromArgumentLines, opaque, rendered)
import CabalSandstone.GhcArguments
import CabalSandstone.Tools

-- | The variables that the builder reads, next to those that every
-- builder gets.
unitPlanEnvironment
  :: Text
  -- ^ The store path of @ghc@.
  -> StorePath
  -- ^ The source directory of the unit's package.
  -> [Text]
  -- ^ The arguments of @Setup configure@ from cabal's plan, without the
  -- compiler, the package databases and the install directories.
  -> [Text]
  -- ^ The installed units that this unit depends on, directly or not.
  -> Bool
  -- ^ Whether the unit is a library, which is registered in a package
  -- database.
  -> [(Text, Text)]
unitPlanEnvironment ghc source configureArguments dependencies isRegistered =
  [ ("ghc", ghc)
  , ("source", renderStorePath source)
  , ("configureArguments", argumentLines configureArguments)
  , ("dependencies", argumentLines dependencies)
  , ("isRegistered", if isRegistered then "1" else "")
  ]

defaultSetupScript :: String
defaultSetupScript = "import Distribution.Simple\nmain = defaultMain\n"

unitPlanBuilder :: IO ()
unitPlanBuilder = do
  let storePathFromEnvironment variable = either fail pure . parseStorePath . T.pack =<< getEnv variable

  ghc <- storePathFromEnvironment "ghc"
  source <- storePathFromEnvironment "source"
  tools <- toolsFromEnvironment id
  platform <- T.pack <$> getEnv "system"
  planName <- T.pack <$> getEnv "name"
  installName <- case T.stripSuffix ".drv" planName of
    Nothing -> fail $ "the name of a unit plan derivation must end in .drv, because its output is a derivation: " <> show planName
    Just name -> pure name
  buildTop <- getEnv "NIX_BUILD_TOP"
  planConfigureArguments <- fromArgumentLines . T.pack <$> getEnv "configureArguments"
  dependencies <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "dependencies"
  isRegistered <- not . null <$> getEnv "isRegistered"
  dependencyPackageDbs <- fmap concat $ for dependencies $ \dependency -> do
    let packageDb = T.unpack (renderStorePath dependency) </> "package.conf.d"
    exists <- doesDirectoryExist packageDb
    pure [T.pack packageDb | exists]
  -- Both the plan's configure and the install derivation's configure
  -- pass these, so that both compute the same @ghc@ flags.
  let sharedConfigureArguments =
        planConfigureArguments
          <> ["--package-db=clear", "--package-db=global"]
          <> map ("--package-db=" <>) dependencyPackageDbs

  let ghcBin = T.unpack (renderStorePath ghc) </> "bin"
      bashExecutable = T.unpack (renderStorePath (bash tools)) </> "bin/bash"
      work = buildTop </> "work"
      setupExecutable = buildTop </> "Setup"
      capturedArguments = buildTop </> "ghc-arguments"
      shimDirectory = buildTop </> "ghc-shim"
      shim = shimDirectory </> "ghc"
      configuredTree = buildTop </> "configured-dist"

  callProcess "cp" ["-r", "--no-preserve=mode", T.unpack (renderStorePath source), work]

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

  (graph, lookupVertex, moduleFlags, sourceFiles, outputDirectory, extraFiles) <- withCurrentDirectory work $ do
    hasSetup <- (||) <$> doesFileExist "Setup.hs" <*> doesFileExist "Setup.lhs"
    unless hasSetup $ writeFile "Setup.hs" defaultSetupScript
    setupSource <- (\isLiterate -> if isLiterate then "Setup.lhs" else "Setup.hs") <$> doesFileExist "Setup.lhs"
    callProcess (ghcBin </> "ghc")
      ["--make", "-outputdir", buildTop </> "setup-objects", "-o", setupExecutable, setupSource]

    -- The plan's arguments name the compiler too, and the last one
    -- counts.
    callProcess setupExecutable $
      ["configure"]
        <> map T.unpack sharedConfigureArguments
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
      ["-M", "-dep-makefile", buildTop </> "module-graph.mk"] <> map T.unpack flags

    rawMakefile <- T.readFile (buildTop </> "module-graph.mk")
    let (makefile, sourceFiles) = remapMakefile outputDirectory rawMakefile
    (graph, lookupVertex) <- case parseMakefile makefile of
      Failure errors -> fail $ show errors
      Success parsed -> pure parsed

    let moduleNames = dottedName . (\(module', _, _) -> module') . lookupVertex <$> vertices graph
    extraFiles <- packageExtraFiles work
    pure (graph, lookupVertex, filter (`notElem` moduleNames) flags, sourceFiles, outputDirectory, extraFiles)

  T.putStrLn $ "ghc flags of every module: " <> T.unwords moduleFlags

  let sourcePathOf module' = Map.findWithDefault
        (pathNoExt module' <> "." <> T.unpack (sourceExt module'))
        (pathNoExt module', sourceExt module')
        sourceFiles
      builtDerivation = built . opaque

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
    let configuredDirectories = [WorkingDirectoryEntry "dist" (opaque configuredTreePath)]

    extraFileEntries <- for extraFiles $ \relative -> do
      inserted <- insert (work </> relative) (storeNameify $ T.pack $ takeFileName relative)
      pure $ WorkingDirectoryEntry (T.pack relative) (opaque inserted)

    interfaceNormalizer <- writeInterfaceNormalizerDerivation storeDir remoteStoreOps
      (opaque ghc) (opaque (bash tools)) (opaque (coreutils tools)) platform

    let options = CompileOptions
          { ghcPath = opaque ghc
          , bashPath = opaque (bash tools)
          , coreutilsPath = opaque (coreutils tools)
          , lndirPath = opaque (lndir tools)
          , buildPlatform = platform
          , ghcFlags = moduleFlags
          , outputDirectory = outputDirectory
          , flagInputs = map opaque dependencies
          , workingDirectoryEntries = configuredDirectories <> extraFileEntries
          , interfaceNormalizer = builtDerivation interfaceNormalizer
          }

    moduleDrvs <- writeModuleDerivations (liftIO . T.putStrLn) storeDir remoteStoreOps options work sourcePathOf graph lookupVertex
    moduleTree <- writeModuleTreeDerivation storeDir remoteStoreOps options (bad $ installName <> "-modules") moduleDrvs
    setup <- insert setupExecutable "Setup"

    let ghcText = renderStorePath ghc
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
          , builtDerivation moduleTree
          ]
          <> map opaque dependencies
      , platform = platform
      , builder = renderStorePath (bash tools) <> "/bin/bash"
      , args = V.fromList
          [ "-c"
          , T.intercalate ";" $
            [ "set -eu"
            , "cp -r --no-preserve=mode " <> renderStorePath source <> " work"
            , "cd work"
            , T.unwords $
                [setupText, "configure"]
                  <> map shellQuote sharedConfigureArguments
                  <> [ "--with-ghc=" <> ghcText <> "/bin/ghc"
                     , "--with-ghc-pkg=" <> ghcText <> "/bin/ghc-pkg"
                     , "\"--prefix=$out\""
                     ]
            , "mkdir -p " <> shellQuote outputDirectory
            -- ghc compiles a module again when its dynamic object is older
            -- than its object, so the copies keep the store's timestamps,
            -- which are all equal.
            , "cp -r --no-preserve=mode --preserve=timestamps " <> rendered (builtDerivation moduleTree) <> "/. " <> shellQuote outputDirectory <> "/"
            , setupText <> " build"
            , setupText <> " copy"
            ]
            <> (if isRegistered
                  then
                    [ setupText <> " register --gen-pkg-config=\"$NIX_BUILD_TOP/package-registration\""
                    , "mkdir -p $out/package.conf.d"
                    , "if [ -d \"$NIX_BUILD_TOP/package-registration\" ]; then cp \"$NIX_BUILD_TOP\"/package-registration/* $out/package.conf.d/; else cp \"$NIX_BUILD_TOP/package-registration\" $out/package.conf.d/" <> installName <> ".conf; fi"
                    , ghcText <> "/bin/ghc-pkg recache --package-db=$out/package.conf.d"
                    ]
                  else ["mkdir -p $out"])
          ]
      , env = Map.fromList
          [ ("out", renderPlaceholder $ createPlaceholder out)
          , ("PATH", renderStorePath (coreutils tools) <> "/bin")
          , ("LANG", "C.UTF-8")
          ]
      }

    registerOutput installDrv out
    pure installDrv

  installDrv <- either (fail . show) pure installDerivationOrError
  T.putStrLn $ "unit plan: " <> renderStorePath installDrv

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
