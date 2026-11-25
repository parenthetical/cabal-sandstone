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
import System.FilePath (isAbsolute, splitDirectories, takeDirectory, takeExtension, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess, readProcess)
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
  hPutStrLn stderr $ "cabal-sandstone: cabal compiles these modules itself: " <> reason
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
      -- The paths of the component's build directory: the output
      -- directories, the autogen directories and cabal_macros.h.
      buildPaths =
        [ path
        | argument <- argumentsWithoutPackageDbs
        , Just path <- [pathOfArgument argument]
        , not ("/nix/store/" `List.isPrefixOf` path)
        , not ((packageDirectory <> "/") `List.isPrefixOf` path) || "dist-newstyle" `elem` splitDirectories path
        ]
      componentDistDirectory = commonDirectory buildPaths
      mapPath = T.replace (T.pack componentDistDirectory) (T.pack sandboxDistDirectory)
        . T.replace (T.pack (packageDirectory <> "/")) ""
      sandboxArguments =
        [ mapPath (T.pack argument) | argument <- argumentsWithoutPackageDbs ]
          <> ["-package-db", T.pack (sandboxDependencyDirectory </> "package.conf.d")]
      hostOutputDirectory = T.unpack (outputDirectoryOf (map T.pack hostArguments))

  when (null buildPaths) $ decline "the call doesn't name a build directory"
  case [argument | argument <- sandboxArguments, Just path <- [pathOfArgument (T.unpack argument)], not ("/nix/store/" `List.isPrefixOf` path)] of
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
    makefileText <- mapPath <$> T.readFile hostMakefile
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
    forM_ [entry | entry <- packageEntries, entry /= sandboxDistDirectory, entry /= sandboxDependencyDirectory] $ \entry ->
      createFileLink (packageDirectory </> entry) (stage </> entry)
    createDirectoryLink componentDistDirectory (stage </> sandboxDistDirectory)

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
      configured <- generatedFiles componentDistDirectory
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
      copyTree configuredFiles componentDistDirectory configuredTree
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
            }
      moduleDrvs <- writeModuleDerivations (const (pure ())) storeDir declaredStoreOps options stage sourcePathOf moduleInputsOf graph lookupVertex
      writeModuleTreeDerivation storeDir declaredStoreOps options (bad "haskell-modules") moduleDrvs

    treeDerivation <- either (fail . show) pure treePathOrError
    let storeArguments
          | null storeRoot = []
          | otherwise = ["--store", "unix://" <> daemonSocket <> "?root=" <> storeRoot]
    output <- readProcess "nix" (
      ["--extra-experimental-features", "nix-command ca-derivations"]
        <> storeArguments
        <> ["build", "--no-link", "--print-out-paths", T.unpack (renderStorePath treeDerivation) <> "^out"]) ""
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

-- | The absolute path in an argument such as @-i/path@, @-I/path@,
-- @-optP/path@ or @/path@.
pathOfArgument :: String -> Maybe FilePath
pathOfArgument argument =
  List.find isAbsolute $
    argument : mapMaybe (`List.stripPrefix` argument) ["-i", "-I", "-optP", "-optc", "-L"]

-- | The longest directory that contains all the paths.
commonDirectory :: [FilePath] -> FilePath
commonDirectory [] = "/"
commonDirectory paths =
  "/" </> foldr1 (</>) (if null common then ["."] else common)
  where
    split = map (filter (/= "/") . splitDirectories) paths
    common = foldr1 commonPrefix split
    commonPrefix (x : xs) (y : ys) | x == y = x : commonPrefix xs ys
    commonPrefix _ _ = []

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
