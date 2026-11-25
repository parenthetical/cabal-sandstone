-- | Compiles each module of a component that the cabal fork builds
-- in-library in a derivation of its own, then copies the outputs to where
-- the compiler call would have written them. Exit code 3 makes cabal
-- compile the modules itself.
module CabalSandstone.HaskellModuleBuilder
  ( haskellModuleBuilder
  ) where

import Control.Monad (forM, forM_, when)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString qualified as BS
import Data.Graph (vertices)
import Data.List qualified as List
import Data.Map qualified as Map
import Data.Maybe (mapMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import Data.Traversable (for)
import Data.Validation (Validation (..))
import Distribution.InstalledPackageInfo (InstalledPackageInfo (..), parseInstalledPackageInfo, showInstalledPackageInfo)
import Distribution.Pretty (prettyShow)
import Distribution.Types.UnitId (mkUnitId)
import System.Directory
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath (isAbsolute, splitDirectories, takeDirectory, takeExtension, takeFileName, (</>))
import Control.Exception (bracket)
import GHC.Conc (getNumProcessors)
import GHC.IO.Handle.Lock (LockMode (ExclusiveLock), hLock, hTryLock)
import System.IO (IOMode (AppendMode), hClose, hPutStrLn, openFile, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess, getCurrentPid, readProcess)
import Text.Read (readMaybe)

import Sandstone.CompileModules hiding (compileDerivation)
import Sandstone.GhcMakefile.Graph
import Sandstone.GhcMakefile.Parse
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad)

import CabalSandstone.Derivations (opaque)
import CabalSandstone.GhcArguments
import CabalSandstone.Tools
import CabalSandstone.UnitPlan
  ( dottedName
  , includeDirectoryFiles
  , packageExtraFiles
  , sourceEnablesSplices
  , supportsInterfacesWithoutSelfRecompilation
  )

-- | Stop and let cabal compile the modules.
decline :: String -> IO a
decline reason = do
  packageDirectory <- getCurrentDirectory
  hPutStrLn stderr $ "cabal-sandstone: cabal compiles the modules in " <> packageDirectory <> " itself: " <> reason
  exitWith (ExitFailure 3)

-- | Where the component's build directory is in a compile derivation's
-- working directory. The working directory is the package's directory.
sandboxDistDirectory :: FilePath
sandboxDistDirectory = "dist"

-- | Where the package database with the dependencies is, relative to the
-- working directory. Each dependency's files are next to it, in a
-- directory named after the unit.
sandboxDependencyDirectory :: FilePath
sandboxDependencyDirectory = "sandstone-dependencies"

haskellModuleBuilder :: FilePath -> IO ()
haskellModuleBuilder commandsFile = do
  calls <- lines <$> readFile commandsFile
  (compilerPath, hostArguments) <- case calls of
    [call] | Just parsed <- readMaybe call -> pure (parsed :: (FilePath, [String]))
    [_] -> fail $ "not a compiler call: " <> show calls
    _ -> decline "the component has more than one compiler call, such as for profiling"
  compilerExecutable <- canonicalizePath compilerPath
  ghc <- either (const (decline $ "the compiler is not in the Nix store: " <> compilerExecutable)) pure $
    storeObjectOf (T.pack compilerExecutable)
  when (any (`elem` ["-fwrite-ide-info", "-prof", "-fhpc"]) hostArguments) $
    decline "the call writes files that the compile derivations don't output"

  packageDirectory <- getCurrentDirectory
  tools <- toolsFromEnvironment $ \name -> "CABAL_SANDSTONE_" <> map toUpperAscii name
  daemonSocket <- maybe "/nix/var/nix/daemon-socket/socket" id <$> lookupEnv "CABAL_SANDSTONE_DAEMON_SOCKET"
  storeRoot <- maybe "" id <$> lookupEnv "CABAL_SANDSTONE_STORE_ROOT"

  let ghcBin = T.unpack (renderStorePath ghc) </> "bin"
      (hostPackageDbs, argumentsWithoutPackageDbs) = takePackageDbs hostArguments
  -- Cabal puts all of the component's build paths under the parent of
  -- global-autogen, relative to the package's directory when they're
  -- inside it.
  componentBuildDirectory <-
    case [ path | argument <- argumentsWithoutPackageDbs, Just path <- [List.stripPrefix "-i" argument], takeFileName path == "global-autogen" ] of
      path : _ -> pure (takeDirectory path)
      [] -> decline "the call doesn't name Cabal's global-autogen directory"
  let mapPath path
        | Just rest <- belowDirectory (packageDirectory </> componentBuildDirectory) path = inSandboxDist rest
        | Just rest <- belowDirectory componentBuildDirectory path = inSandboxDist rest
        | Just rest <- belowDirectory packageDirectory path = if null rest then "." else rest
        | otherwise = path
      inSandboxDist rest = if null rest then sandboxDistDirectory else sandboxDistDirectory </> rest
      sandboxArguments =
        map (T.pack . mapPathInArgument mapPath) argumentsWithoutPackageDbs
          <> ["-package-db", T.pack (sandboxDependencyDirectory </> "package.conf.d")]
      hostOutputDirectory = T.unpack (outputDirectoryOf (map T.pack hostArguments))

  case [ argument | argument <- sandboxArguments, isOutside (pathInArgument (T.unpack argument)) ] of
    [] -> pure ()
    outside -> decline $ "the call names paths outside the package and its build directory: " <> show outside

  ghcVersion <- readProcess (ghcBin </> "ghc") ["--numeric-version"] ""
  let compileArguments =
        filter (`notElem` ["--make", "-no-link"]) (dropParallelFlags sandboxArguments)
          <> ["-fno-write-if-self-recomp" | supportsInterfacesWithoutSelfRecompilation ghcVersion]
      outputDirectory = outputDirectoryOf compileArguments

  -- The units that the component depends on, directly or not, from the
  -- package databases that cabal passes. The compiler's own packages are
  -- in its global database, which is part of the compiler's store path.
  databaseUnits <- fmap (Map.fromList . concat) $ for hostPackageDbs $ \database -> do
    exists <- doesDirectoryExist database
    entries <- if exists then filter (".conf" `List.isSuffixOf`) <$> listDirectory database else pure []
    forM entries $ \entry -> do
      contents <- BS.readFile (database </> entry)
      case parseInstalledPackageInfo contents of
        Left errors -> fail $ "cannot read the package entry " <> database </> entry <> ": " <> show errors
        Right (_, unit) -> pure (installedUnitId unit, unit)
  let directDependencies = [mkUnitId unitId | ("-package-id", unitId) <- pairs hostArguments]
      dependencyClosure = go Set.empty directDependencies
        where
          go seen [] = seen
          go seen (unitId : rest)
            | unitId `Set.member` seen = go seen rest
            | otherwise = case Map.lookup unitId databaseUnits of
                Nothing -> go seen rest
                Just unit -> go (Set.insert unitId seen) (depends unit <> rest)
      dependencies = [unit | unitId <- Set.toList dependencyClosure, Just unit <- [Map.lookup unitId databaseUnits]]

  withSystemTempDirectory "cabal-sandstone-modules" $ \temporary -> do
    -- The module graph, with the host's paths.
    let hostMakefile = temporary </> "module-graph.mk"
        hostCompileArguments = filter (`notElem` ["--make", "-no-link"]) hostArguments
    callProcess (ghcBin </> "ghc") $ ["-M", "-include-cpp-deps", "-dep-makefile", hostMakefile] <> hostCompileArguments
    makefileText <- mapMakefilePaths mapPath <$> T.readFile hostMakefile
    let (unitMakefile, _) = splitPackageImports makefileText
        (makefile, sourceFiles, cppIncludedFiles) = remapMakefile outputDirectory unitMakefile
    (graph, lookupVertex) <- case parseMakefile makefile of
      Failure errors -> fail $ show errors
      Success parsed -> pure parsed

    -- The package's files and the component's build directory at the
    -- paths that the mapped arguments use.
    let stage = temporary </> "stage"
    createDirectory stage
    packageEntries <- listDirectory packageDirectory
    -- Files are copied: adding a link to the store stores the link, and
    -- a module at the package's top level is added from here.
    forM_ [entry | entry <- packageEntries, entry /= sandboxDistDirectory, entry /= sandboxDependencyDirectory] $ \entry -> do
      isDirectory <- doesDirectoryExist (packageDirectory </> entry)
      if isDirectory
        then createDirectoryLink (packageDirectory </> entry) (stage </> entry)
        else copyFile (packageDirectory </> entry) (stage </> entry)
    createDirectoryLink (packageDirectory </> componentBuildDirectory) (stage </> sandboxDistDirectory)

    let moduleOf = (\(module', _, _) -> module') . lookupVertex
        sourcePathOf module' = Map.findWithDefault
          (pathNoExt module' <> "." <> T.unpack (sourceExt module'))
          (pathNoExt module', sourceExt module')
          sourceFiles
        moduleNames = map (dottedName . moduleOf) (vertices graph)
        sourceFileArguments = map T.pack (Map.elems sourceFiles)
        isTarget argument = argument `elem` moduleNames || argument `elem` sourceFileArguments
        moduleFlags = filter (not . isTarget) compileArguments
        unitHasSplices = any (`elem` moduleFlags) ["-XTemplateHaskell", "-XQuasiQuotes"]

    modulesWithSplices <- fmap (Set.fromList . concat) $ for (map moduleOf (vertices graph)) $ \module' -> do
      moduleSource <- T.decodeUtf8Lenient <$> BS.readFile (stage </> sourcePathOf module')
      pure [module' | unitHasSplices || sourceEnablesSplices moduleSource]
    let needsLibraries = not (Set.null modulesWithSplices)
        dynamicObjectFlags
          | not needsLibraries || any (`elem` moduleFlags) ["-dynamic-too", "-dynamic"] = []
          | otherwise = ["-dynamic-too", "-dynosuf", "dyn_o", "-dynhisuf", "dyn_hi"]

    (extraFiles, configuredFiles) <- withCurrentDirectory stage $ do
      statedFiles <- packageExtraFiles stage
      includeDirectoryExtraFiles <- includeDirectoryFiles moduleFlags
      configured <- generatedFiles (packageDirectory </> componentBuildDirectory)
      pure (List.nub (statedFiles <> includeDirectoryExtraFiles), configured)

    -- Each dependency's interfaces, headers and, for splices, libraries,
    -- and its package entry with those at paths relative to the entry.
    let dependencyDatabase = temporary </> "package.conf.d"
    createDirectory dependencyDatabase
    dependencyTrees <- for dependencies $ \unit -> do
      let name = prettyShow (installedUnitId unit)
          tree = temporary </> "dependencies" </> name
          unitPath subdirectory = "${pkgroot}" </> name </> subdirectory
      forM_ (importDirs unit) $ \directory ->
        copyMatching isInterfaceFile directory (tree </> "interfaces")
      forM_ (includeDirs unit) $ \directory ->
        copyMatching (const True) directory (tree </> "include")
      when needsLibraries $
        forM_ (List.nub (libraryDirs unit <> libraryDynDirs unit)) $ \directory ->
          copyMatching isLibraryFile directory (tree </> "lib")
      createDirectoryIfMissing True tree
      let relocated = unit
            { importDirs = [unitPath "interfaces" | not (null (importDirs unit))]
            , includeDirs = [unitPath "include" | not (null (includeDirs unit))]
            , libraryDirs = [unitPath "lib" | needsLibraries, not (null (libraryDirs unit))]
            , libraryDynDirs = [unitPath "lib" | needsLibraries, not (null (libraryDynDirs unit))]
            , libraryDirsStatic = []
            , haddockInterfaces = []
            , haddockHTMLs = []
            }
      writeFile (dependencyDatabase </> name <> ".conf") (showInstalledPackageInfo relocated)
      pure (name, tree)
    callProcess (ghcBin </> "ghc-pkg") ["recache", "--package-db=" <> dependencyDatabase]

    treePathOrError <- runStoreRpc daemonSocket $ do
      let insert path name = do
            Right inserted <- insertFileFromPath declaredStoreOps path (storeNameify (T.pack name))
            pure inserted
          copyTree files source target = liftIO $ forM_ files $ \relative -> do
            createDirectoryIfMissing True (takeDirectory (target </> relative))
            copyFile (source </> relative) (target </> relative)

      databasePath <- insert dependencyDatabase "package-database"
      dependencyEntries <- for dependencyTrees $ \(name, tree) -> do
        inserted <- insert tree name
        pure $ WorkingDirectoryEntry (T.pack (sandboxDependencyDirectory </> name)) (opaque inserted) ""

      let configuredTree = temporary </> "configured-dist"
      liftIO $ createDirectoryIfMissing True configuredTree
      copyTree configuredFiles (packageDirectory </> componentBuildDirectory) configuredTree
      configuredPath <- insert configuredTree "configured-dist"

      extraFileEntries <-
        if null extraFiles
          then pure []
          else do
            let extraFilesTree = temporary </> "extra-files"
            copyTree extraFiles stage extraFilesTree
            inserted <- insert extraFilesTree "extra-files"
            pure [WorkingDirectoryEntry "." (opaque inserted) ""]

      includedFileEntries <- fmap Map.fromList $ for (zip [0 :: Int ..] (Map.toList cppIncludedFiles)) $ \(index, (moduleKey, files)) -> do
        let includedFilesDirectory = temporary </> "included-files" </> show index
        copyTree files stage includedFilesDirectory
        inserted <- insert includedFilesDirectory "included-files"
        pure (moduleKey, WorkingDirectoryEntry "." (opaque inserted) "")

      let sharedEntries =
            WorkingDirectoryEntry (T.pack (sandboxDependencyDirectory </> "package.conf.d")) (opaque databasePath) ""
              : dependencyEntries
          moduleInputsOf module' = ModuleInputs
            { externalInterfaces = []
            , moduleEntries =
                sharedEntries <> maybe [] pure (Map.lookup (pathNoExt module', sourceExt module') includedFileEntries)
            , runsImportedCode = module' `Set.member` modulesWithSplices
            }
          options = CompileOptions
            { ghcPath = opaque ghc
            , bashPath = opaque (bash tools)
            , coreutilsPath = opaque (coreutils tools)
            , lndirPath = opaque (lndir tools)
            , buildPlatform = "x86_64-linux"
            , ghcFlags = moduleFlags <> dynamicObjectFlags
            , workingDirectory = "work"
            , outputDirectory = outputDirectory
            , flagInputs = []
            , toolPaths = []
            , workingDirectoryEntries =
                WorkingDirectoryEntry (T.pack sandboxDistDirectory) (opaque configuredPath) ""
                  : extraFileEntries
            , allowSubstitutes = False
            }
      moduleDrvs <- writeModuleDerivations (const (pure ())) storeDir declaredStoreOps options stage sourcePathOf moduleInputsOf graph lookupVertex
      writeModuleTreeDerivation storeDir declaredStoreOps options (bad "haskell-modules") moduleDrvs

    treeDerivation <- either (fail . show) pure treePathOrError
    let storeArguments
          | null storeRoot = []
          | otherwise = ["--store", "unix://" <> daemonSocket <> "?root=" <> storeRoot]
    output <- withJobSlots (length (vertices graph)) $ \jobs ->
      readProcess "nix" (
        ["--extra-experimental-features", "nix-command ca-derivations"]
          <> storeArguments
          <> ["build", "--no-link", "--print-out-paths", "--max-jobs", show jobs, T.unpack (renderStorePath treeDerivation) <> "^out"]) ""
    tree <- case lines output of
      [path] -> pure (storeRoot <> path)
      _ -> fail $ "nix build printed more than one path: " <> output
    createDirectoryIfMissing True hostOutputDirectory
    callProcess (renderStorePathFile (coreutils tools) "bin/cp") ["-r", "--no-preserve=mode", tree </> ".", hostOutputDirectory </> "."]
  where
    renderStorePathFile path file = T.unpack (renderStorePath path) </> file
    toUpperAscii character
      | character >= 'a' && character <= 'z' = toEnum (fromEnum character - 32)
      | otherwise = character

-- | cabal runs builders in parallel and the daemon applies max-jobs per
-- client, so builders share one slot per core (or @CABAL_SANDSTONE_JOBS@).
-- A slot is a file lock, so a builder that dies frees its slots.
withJobSlots :: Int -> (Int -> IO a) -> IO a
withJobSlots requestedSlots action = do
  configuredSlots <- (>>= readMaybe) <$> lookupEnv "CABAL_SANDSTONE_JOBS"
  slotCount <- maybe getNumProcessors pure configuredSlots
  runtimeDirectory <- maybe "/tmp" id <$> lookupEnv "XDG_RUNTIME_DIR"
  let slotDirectory = runtimeDirectory </> "cabal-sandstone-job-slots"
  createDirectoryIfMissing True slotDirectory
  bracket
    (forM [0 .. max 1 slotCount - 1] $ \slot -> openFile (slotDirectory </> show slot) AppendMode)
    (mapM_ hClose)
    $ \slotFiles -> do
      let takeFree taken [] = pure taken
          takeFree taken (slotFile : rest)
            | length taken >= max 1 requestedSlots = pure taken
            | otherwise = do
                isFree <- hTryLock slotFile ExclusiveLock
                takeFree (if isFree then slotFile : taken else taken) rest
      taken <- takeFree [] slotFiles
      jobs <-
        if null taken
          then do
            processId <- getCurrentPid
            hLock (slotFiles !! (fromIntegral processId `mod` length slotFiles)) ExclusiveLock
            pure 1
          else pure (length taken)
      action jobs

-- | Take the @-package-db@ options out of the arguments.
takePackageDbs :: [String] -> ([FilePath], [String])
takePackageDbs = go [] []
  where
    go databases kept = \case
      "-package-db" : database : rest -> go (database : databases) kept rest
      argument : rest -> go databases (argument : kept) rest
      [] -> (reverse databases, reverse kept)

pairs :: [String] -> [(String, String)]
pairs (first : second : rest) = (first, second) : pairs (second : rest)
pairs _ = []

-- | The options whose value follows without a space and can be a path.
pathOptionPrefixes :: [String]
pathOptionPrefixes = ["-i", "-I", "-optP", "-optc", "-L"]

-- | The path in an argument such as @-ipath@, @-Ipath@ or @-optPpath@, or
-- the argument itself.
pathInArgument :: String -> FilePath
pathInArgument argument =
  case mapMaybe (`List.stripPrefix` argument) pathOptionPrefixes of
    path : _ | not (null path) -> path
    _ -> argument

mapPathInArgument :: (FilePath -> FilePath) -> String -> String
mapPathInArgument mapPath argument =
  case [ (prefix, path) | prefix <- pathOptionPrefixes, Just path <- [List.stripPrefix prefix argument], not (null path) ] of
    (prefix, path) : _ -> prefix <> mapPath path
    [] -> mapPath argument

-- | The rest of a path below a directory, or 'Nothing' if it is not below
-- it.
belowDirectory :: FilePath -> FilePath -> Maybe FilePath
belowDirectory directory path
  | path == directory = Just ""
  | otherwise = List.stripPrefix (directory <> "/") path

-- | A path that a compile derivation doesn't have: an absolute path
-- outside the store, or a relative path that leaves the package.
isOutside :: FilePath -> Bool
isOutside path
  | isAbsolute path = not ("/nix/store/" `List.isPrefixOf` path)
  | otherwise = ".." `elem` splitDirectories path

mapMakefilePaths :: (FilePath -> FilePath) -> T.Text -> T.Text
mapMakefilePaths mapPath = T.unlines . map mapLine . T.lines
  where
    mapLine line = case T.breakOn " : " line of
      (target, rest)
        | Just prerequisite <- T.stripPrefix " : " rest ->
            mapText target <> " : " <> mapText prerequisite
      _ -> line
    mapText = T.pack . mapPath . T.unpack

isInterfaceFile :: FilePath -> Bool
isInterfaceFile file = any (`List.isSuffixOf` takeExtension file) ["hi", "hi-boot"]

isLibraryFile :: FilePath -> Bool
isLibraryFile file = takeExtension file `elem` [".a", ".so", ".dylib"]

-- | Copy the files below a directory that match, keeping their paths
-- relative to it.
copyMatching :: (FilePath -> Bool) -> FilePath -> FilePath -> IO ()
copyMatching matches source target = do
  exists <- doesDirectoryExist source
  when exists $ do
    entries <- listDirectory source
    forM_ entries $ \entry -> do
      isDirectory <- doesDirectoryExist (source </> entry)
      if isDirectory
        then copyMatching matches (source </> entry) (target </> entry)
        else when (matches entry) $ do
          createDirectoryIfMissing True target
          copyFile (source </> entry) (target </> entry)

-- | The files of a build directory that compiling reads: generated
-- sources and headers, and the autogen directories. Not the outputs of
-- earlier builds.
generatedFiles :: FilePath -> IO [FilePath]
generatedFiles root = go ""
  where
    go relative = do
      entries <- listDirectory (root </> relative)
      fmap concat $ for entries $ \entry -> do
        let path = relative </> entry
        isDirectory <- doesDirectoryExist (root </> path)
        if isDirectory
          then go path
          else pure [path | isGenerated path]
    isGenerated path =
      "autogen" `elem` splitDirectories path
        || takeExtension path `elem` [".hs", ".lhs", ".hs-boot", ".lhs-boot", ".hsig", ".h", ".inc"]
