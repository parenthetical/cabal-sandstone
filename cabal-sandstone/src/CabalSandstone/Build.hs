-- | The @cabal sandstone@ command. It adds the project's files to the
-- store, writes the derivations that describe the compiler, plan the
-- project and write the project's derivations, and runs @nix build@ on
-- the output of the derivation that the last one writes.
module CabalSandstone.Build
  ( buildCommand
  , projectFiles
  , packageSourceFiles
  ) where

import Control.Exception (IOException, catch)
import Control.Monad (filterM, forM, mfilter, unless, when)
import Data.Maybe (isJust)
import Data.List qualified as List
import Data.Text (Text)
import Data.Text qualified as T
import Sandstone.StringContext (contextText)
import Data.Text.IO qualified as T
import Data.Traversable (for)
import System.Directory
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitFailure, exitSuccess)
import System.FilePath (isAbsolute, makeRelative, normalise, splitDirectories, takeDirectory, takeExtension, takeFileName, (</>))
import System.IO (hPutStrLn, stderr)
import System.Process hiding (env)

import Distribution.Client.DistDirLayout (ProjectRoot (..), defaultDistDirLayout)
import Distribution.Client.HttpUtils (configureTransport)
import Distribution.Client.ProjectConfig (readProjectFilesConfig)
import Distribution.Client.ProjectConfig.Import (projectSkeletonImports)
import Distribution.Client.ProjectConfig.Types (defaultProjectFileParser)
import Distribution.Client.RebuildMonad (runRebuild)
import Distribution.Client.SrcDist (allPackageSourceFiles)
import Distribution.Client.Utils (tryReadAddSourcePackageDesc)
import Distribution.PackageDescription (BuildType (Simple), buildType, packageHeader)
import Distribution.PackageDescription.Configuration (flattenPackageDescription)
import Distribution.Solver.Types.ProjectConfigPath (currentProjectConfigPath)
import Distribution.Verbosity (defaultVerbosityHandles, mkVerbosity, silent)

import Sandstone.CompileModules (storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), out)

import CabalSandstone.CompilerDescription (compilerDescriptionDerivation)
import CabalSandstone.Derivations
import CabalSandstone.LockFile
import CabalSandstone.Project (packageSourceLines)
import CabalSandstone.Tools

data BuildOptions = BuildOptions
  { ghcDerivingPath :: Maybe Text
  , daemonSocket :: Maybe FilePath
  , nixStore :: Maybe String
  , packageIndexPath :: Maybe Text
  , pkgConfigMapPath :: Maybe Text
  , libraryMapPath :: Maybe Text
  , lockFilePath :: Maybe FilePath
  , systemDependencyPaths :: [Text]
  , outLink :: Maybe FilePath
  , dryRun :: Bool
  , projectDirectory :: FilePath
  }

defaultBuildOptions :: BuildOptions
defaultBuildOptions = BuildOptions
  { ghcDerivingPath = Nothing
  , daemonSocket = Nothing
  , nixStore = Nothing
  , packageIndexPath = Nothing
  , pkgConfigMapPath = Nothing
  , libraryMapPath = Nothing
  , lockFilePath = Nothing
  , systemDependencyPaths = []
  , outLink = Just "result"
  , dryRun = False
  , projectDirectory = "."
  }

usage :: String
usage = unlines
  [ "Usage: cabal sandstone [--ghc DERIVING_PATH] [OPTIONS] [PROJECT_DIRECTORY]"
  , ""
  , "  --ghc DERIVING_PATH    ghc as a store path or as DERIVATION^OUTPUT"
  , "                         (default: $CABAL_SANDSTONE_GHC)"
  , "  --package-index DERIVING_PATH"
  , "                         an all-cabal-hashes archive, for dependencies from Hackage"
  , "                         (default: $CABAL_SANDSTONE_PACKAGE_INDEX)"
  , "  --pkg-config-map DERIVING_PATH"
  , "                         the pkg-config modules that packages can depend on, a file"
  , "                         that nix/pkg-config-map.nix writes"
  , "                         (default: $CABAL_SANDSTONE_PKG_CONFIG_MAP)"
  , "  --library-map DERIVING_PATH"
  , "                         the C libraries that extra-libraries can name, a file"
  , "                         that nix/library-map.nix writes"
  , "                         (default: $CABAL_SANDSTONE_LIBRARY_MAP)"
  , "  --lock-file PATH       the hashes of the project's source-repository-packages"
  , "                         (default: cabal-sandstone.lock.json in the project directory)"
  , "  --system-dependency DERIVING_PATH"
  , "                         a C library without a .pc file, or a program, that"
  , "                         packages need; can be given more than once"
  , "  --daemon-socket PATH   the socket of the Nix daemon to add derivations through"
  , "                         (default: the daemon that NIX_REMOTE names)"
  , "  --store URL            the store that nix builds in, when it is not the default"
  , "  --out-link PATH        where to link the result (default: result)"
  , "  --no-link              do not link the result"
  , "  --dry-run              write the derivations, print the one that writes the"
  , "                         project's derivations, and don't build them. Run in"
  , "                         a derivation with the builder-rpc-v0 system feature,"
  , "                         it also makes that derivation the output named out,"
  , "                         so the derivation is a dynamic one"
  , "  --help                 show this text"
  ]

parseBuildOptions :: [String] -> Either String BuildOptions
parseBuildOptions = go defaultBuildOptions
  where
    go options = \case
      [] -> Right options
      "--ghc" : value : rest -> go options{ghcDerivingPath = Just (T.pack value)} rest
      "--package-index" : value : rest -> go options{packageIndexPath = Just (T.pack value)} rest
      "--pkg-config-map" : value : rest -> go options{pkgConfigMapPath = Just (T.pack value)} rest
      "--library-map" : value : rest -> go options{libraryMapPath = Just (T.pack value)} rest
      "--lock-file" : value : rest -> go options{lockFilePath = Just value} rest
      "--system-dependency" : value : rest ->
        go options{systemDependencyPaths = systemDependencyPaths options <> [T.pack value]} rest
      "--daemon-socket" : value : rest -> go options{daemonSocket = Just value} rest
      "--store" : value : rest -> go options{nixStore = Just value} rest
      "--out-link" : value : rest -> go options{outLink = Just value} rest
      "--no-link" : rest -> go options{outLink = Nothing} rest
      "--dry-run" : rest -> go options{dryRun = True} rest
      flag@('-' : _) : _ -> Left $ "unknown option: " <> flag
      directory : rest -> go options{projectDirectory = directory} rest

-- | Build output and version control directories, which are not part
-- of a package's source.
isExcluded :: FilePath -> Bool
isExcluded entry = entry `elem` ["dist", "dist-newstyle", "result"] || "." `List.isPrefixOf` entry

-- | The files of the project directory, relative to it. In a git
-- repository these are the files that git tracks or doesn't ignore, so
-- build directories with other names, such as @dist-profiling@, don't
-- end up in the store. The excluded entries are left out either way.
projectFiles :: FilePath -> IO [FilePath]
projectFiles root = do
  gitExecutable <- maybe "git" (</> "bin/git") <$> lookupEnv "CABAL_SANDSTONE_GIT"
  (exitCode, listed, _) <-
    readProcessWithExitCode gitExecutable
      ["-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard"] ""
    `catch` \(_ :: IOException) -> pure (ExitFailure 1, "", "")
  case exitCode of
    ExitSuccess -> do
      let candidates = filter (not . any isExcluded . splitDirectories) (filter (not . null) (splitOn '\0' listed))
      -- ls-files also lists tracked files that were deleted, and
      -- submodules as single entries.
      filterM (doesFileExist . (root </>)) candidates
    ExitFailure _ -> walk ""
  where
    splitOn separator text = case break (== separator) text of
      (part, []) -> [part]
      (part, _ : rest) -> part : splitOn separator rest
    walk relative = do
      entries <- filter (not . isExcluded) <$> listDirectory (root </> relative)
      fmap concat $ forM entries $ \entry -> do
        let path = relative </> entry
        isDirectory <- doesDirectoryExist (root </> path)
        if isDirectory then walk path else pure [path]

-- | For @build-type: Simple@, the files that @cabal sdist@ archives. Any
-- other build type runs its own @Setup@, which can read any file, so it
-- gets every project file in its directory. Paths are relative to the
-- project root.
packageSourceFiles :: FilePath -> [FilePath] -> FilePath -> IO [FilePath]
packageSourceFiles root files directory = do
  let packageDirectory = root </> directory
      verbosity = mkVerbosity defaultVerbosityHandles silent
  description <-
    flattenPackageDescription
      <$> tryReadAddSourcePackageDesc verbosity packageDirectory "cannot read the package's cabal file"
  if buildType (packageHeader description) == Simple
    then map (normalise . (directory </>)) <$> allPackageSourceFiles verbosity packageDirectory
    else pure [file | file <- files, directory == "." || (directory <> "/") `List.isPrefixOf` file]

-- | Whether planning reads the file: a @.cabal@ file or a project file.
isPlanningInput :: FilePath -> Bool
isPlanningInput file =
  takeExtension file == ".cabal" || "cabal.project" `List.isPrefixOf` takeFileName file

-- | The files that the project's files import, relative to the project
-- root, read with cabal-install's own parser. Planning runs in a
-- derivation, which can't read files outside the project or fetch a URL.
projectImports :: FilePath -> IO [FilePath]
projectImports root = do
  absoluteRoot <- makeAbsolute root
  let verbosity = mkVerbosity defaultVerbosityHandles silent
      distDirLayout = defaultDistDirLayout (ProjectRootImplicit absoluteRoot) Nothing Nothing
  httpTransport <- configureTransport verbosity [] Nothing
  skeleton <- runRebuild absoluteRoot $
    readProjectFilesConfig verbosity defaultProjectFileParser httpTransport distDirLayout
  for (projectSkeletonImports skeleton) $ \case
    (Just uri, _) -> fail $ "the project imports " <> show uri <> ", which cabal sandstone can't fetch"
    (Nothing, path)
      | isAbsolute file || ".." `elem` splitDirectories file ->
          fail $ "the project imports " <> file <> ", which isn't in the project directory"
      | otherwise -> pure (normalise file)
      where
        file = currentProjectConfigPath path

buildCommand :: [String] -> IO ()
buildCommand arguments = do
  when (any (`elem` ["--help", "-h"]) arguments) $ putStr usage >> exitSuccess
  options <- case parseBuildOptions arguments of
    Left problem -> hPutStrLn stderr problem >> hPutStrLn stderr usage >> exitFailure
    Right options -> pure options
  -- The wrapper that the flake makes can set the defaults.
  let orFromEnvironment flagValue variable = case flagValue of
        Just value -> pure (Just value)
        Nothing -> fmap T.pack . mfilter (not . null) <$> lookupEnv variable
  ghc <- orFromEnvironment (ghcDerivingPath options) "CABAL_SANDSTONE_GHC" >>= \case
    Nothing -> hPutStrLn stderr "cabal-sandstone needs --ghc or CABAL_SANDSTONE_GHC" >> hPutStrLn stderr usage >> exitFailure
    Just text -> either fail pure $ parseDerivingPath text
  allCabalHashes <-
    traverse (either fail pure . parseDerivingPath)
      =<< orFromEnvironment (packageIndexPath options) "CABAL_SANDSTONE_PACKAGE_INDEX"
  pkgConfigMap <-
    traverse (either fail pure . parseDerivingPath)
      =<< orFromEnvironment (pkgConfigMapPath options) "CABAL_SANDSTONE_PKG_CONFIG_MAP"
  libraryMap <-
    traverse (either fail pure . parseDerivingPath)
      =<< orFromEnvironment (libraryMapPath options) "CABAL_SANDSTONE_LIBRARY_MAP"
  systemDependencies <- traverse (either fail pure . parseDerivingPath) (systemDependencyPaths options)
  tools <- toolsFromEnvironment wrapperVariable
  builders <- buildersFromEnvironment wrapperVariable allBuilderKinds

  let root = projectDirectory options
  files <- projectFiles root
  imports <- projectImports root
  let planningInputs = List.nub (filter isPlanningInput files <> imports)
      packageDirectories = List.nub [takeDirectory file | file <- files, takeExtension file == ".cabal"]
  unless (not (null packageDirectories)) $
    fail $ "there is no .cabal file in " <> root

  lockedRepositories <- case lockFilePath options of
    Just path -> readLockFile path
    Nothing -> do
      let defaultLockFile = root </> "cabal-sandstone.lock.json"
      exists <- doesFileExist defaultLockFile
      if exists then readLockFile defaultLockFile else pure []

  gitTools <- if null lockedRepositories then pure Nothing else Just <$> gitToolsFromEnvironment

  -- Each package's source is its own store object, so editing one
  -- package doesn't change the others' plan derivations.
  packageSources <- forM packageDirectories $ \directory -> do
    sourceFiles <- packageSourceFiles root files directory
    pure (directory, map (makeRelative directory) sourceFiles)

  -- In a build, the daemon is the one the builder-rpc-v0 system feature
  -- gives the builder, through which the builder also makes the
  -- derivation that writes the project's derivations its own output.
  inBuild <- isJust <$> lookupEnv "NIX_BUILD_TOP"
  (daemon, runRpc) <-
    if inBuild
      then (,) <$> builderStoreConnection <*> pure runBuilderRpc
      else (,) <$> daemonConnection (daemonSocket options) <*> pure runStoreRpc
  added <- runRpc daemon $ do
    let insertListedFiles directory listedFiles name = do
          Right inserted <- insertDirectoryWithListedFiles declaredStoreOps directory listedFiles name
          pure inserted
        insertBuilder derivation = do
          Right inserted <- insertDerivation declaredStoreOps derivation
          pure inserted

    description <- insertListedFiles root planningInputs "project-description"
    sources <- forM packageSources $ \(directory, sourceFiles) ->
      (,) directory <$> insertListedFiles (root </> directory) sourceFiles
        (storeNameify $ T.pack $ "source-" <> takeFileName (if directory == "." then "package" else directory))

    compilerDescription <- insertBuilder $ compilerDescriptionDerivation builders tools ghc systemDependencies
    let compilerDescriptionOutput = built (opaque compilerDescription)

    packageIndex <- for allCabalHashes $ \archive ->
      built . opaque <$> insertBuilder
        ( builderDerivation builders tools "package-index" ValueOutput PackageIndexBuilder
            [("allCabalHashes", rendered archive)]
        )

    repositories <- for [(repository, fetchTools) | repository <- lockedRepositories, Just fetchTools <- [gitTools]] $ \(repository, fetchTools) -> do
      derivation <- either fail pure (repositoryDerivation tools fetchTools repository)
      (,) repository . built . opaque <$> insertBuilder derivation
    let sourceRepositories = repositoryLines [(repository, rendered source) | (repository, source) <- repositories]

    plan <- insertBuilder $
      builderDerivation builders tools "project-plan" ValueOutput ProjectPlanBuilder
        [ ("compilerDescription", rendered compilerDescriptionOutput)
        , ("projectDescription", renderStorePath description)
        , ("packageIndex", maybe "" rendered packageIndex)
        , ("pkgConfigMap", maybe "" rendered pkgConfigMap)
        , ("sourceRepositories", sourceRepositories)
        ]
    let planOutput = built (opaque plan)

    project <- insertBuilder $
      builderDerivation builders tools "project.drv" (DerivationOutput []) ProjectBuilder
        [ ("plan", rendered planOutput)
        , ("compilerDescription", rendered compilerDescriptionOutput)
        , ("projectDescription", renderStorePath description)
        , ("packageSources", packageSourceLines sources)
        , ("ghc", rendered ghc)
        , ("pkgConfigMap", maybe "" rendered pkgConfigMap)
        , ("libraryMap", maybe "" rendered libraryMap)
        , ("systemDependencies", argumentLines (map rendered systemDependencies))
        -- The plan names the repositories' sources, which the builder
        -- reads.
        , ("sourceRepositories", sourceRepositories)
        ]
    when inBuild $ registerOutput project out
    pure project
  projectDerivation <- either (fail . show) pure added

  when (dryRun options) $ do
    T.putStrLn $ contextText (renderStorePath projectDerivation)
    exitSuccess

  let installable = contextText (renderStorePath projectDerivation) <> "^out^out"
      linkArguments = maybe ["--no-link"] (\link -> ["--out-link", link]) (outLink options)
      storeArguments = maybe [] (\store -> ["--store", store]) (nixStore options)
  T.hPutStrLn stderr $ "building " <> installable
  callProcess "nix" $
    ["--extra-experimental-features", "nix-command ca-derivations dynamic-derivations"]
      <> storeArguments
      <> ["build", "-L", "--print-out-paths", T.unpack installable]
      <> linkArguments
