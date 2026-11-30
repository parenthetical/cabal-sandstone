-- | The builder of the planning derivation. It runs cabal's solver and
-- plan elaboration on values only: the compiler description, the
-- project's @cabal.project@ and @.cabal@ files, and the package index.
module CabalSandstone.ProjectPlan
  ( projectPlanBuilder
  , ProjectPlan (..)
  , readProjectPlan
  ) where

import Data.Binary qualified as Binary
import Data.ByteString.Lazy qualified as LBS
import Data.Map qualified as Map
import Data.Text qualified as T
import Data.Traversable (for)
import Distribution.Client.BuildBackend.Types (BuildBackendToolchain (..))
import Distribution.Client.Types.SourceRepo (SourceRepositoryPackage (..))
import Distribution.Client.DistDirLayout (ProjectRoot (..), defaultDistDirLayout)
import Distribution.Client.HttpUtils (configureTransport)
import Distribution.Client.ProjectConfig
import Distribution.Client.ProjectConfig.Legacy (instantiateProjectConfigSkeletonWithCompiler)
import Distribution.Client.ProjectConfig.Types (defaultProjectFileParser)
import Distribution.Client.ProjectPlanning (ElaboratedInstallPlan, ElaboratedSharedConfig, elaborateProjectPlan, solveProjectPlan)
import Distribution.Client.RebuildMonad (runRebuild)
import Distribution.Client.Types.SourcePackageDb (SourcePackageDb (..))
import Distribution.Simple.Compiler (compilerFlavor, compilerInfo)
import Distribution.Simple.InstallDirs (defaultInstallDirs)
import Distribution.Simple.Utils (debugNoWrap)
import Distribution.Solver.Types.PkgConfigDb (PkgConfigDb (..))
import Distribution.Types.PkgconfigName (mkPkgconfigName)
import Distribution.Solver.Types.Progress (foldProgress)
import Distribution.System (Platform (..))
import Distribution.Utils.LogProgress (runLogProgress)
import System.Environment (getEnv, setEnv)
import System.FilePath ((</>))

import CabalSandstone.CompilerDescription
import CabalSandstone.LockFile (parseRepositoryLines)
import CabalSandstone.PackageIndex
import CabalSandstone.PkgConfigMap (PkgConfigMap (..), readPkgConfigMap)

data ProjectPlan = ProjectPlan
  { installPlan :: ElaboratedInstallPlan
  , sharedConfig :: ElaboratedSharedConfig
  }

readProjectPlan :: FilePath -> IO ProjectPlan
readProjectPlan path = uncurry ProjectPlan . Binary.decode <$> LBS.readFile path

projectPlanBuilder :: IO ()
projectPlanBuilder = do
  description <- readCompilerDescription =<< getEnv "compilerDescription"
  projectRoot <- getEnv "projectDescription"
  indexDirectory <- getEnv "packageIndex"
  index <- if null indexDirectory then pure Nothing else Just <$> readPackageIndex indexDirectory
  pkgConfigMapPath <- getEnv "pkgConfigMap"
  pkgConfigModuleNames <-
    if null pkgConfigMapPath then pure [] else Map.keys . pkgConfigModules <$> readPkgConfigMap pkgConfigMapPath
  outputPath <- getEnv "out"
  buildTop <- getEnv "NIX_BUILD_TOP"
  -- The sandbox's home directory does not exist.
  setEnv "HOME" buildTop

  let verbosity = builderVerbosity
      distDirLayout = defaultDistDirLayout (ProjectRootImplicit projectRoot) (Just (buildTop </> "dist-newstyle")) Nothing
      Platform architecture operatingSystem = platform description
      -- The modules of the map count as present with an unknown version,
      -- so planning doesn't build any C library. A version range in
      -- pkgconfig-depends matches every version, and configuring the
      -- unit checks it.
      pkgConfigDb = Just $ PkgConfigDb $ Map.fromList
        [(mkPkgconfigName (T.unpack moduleName), Nothing) | moduleName <- pkgConfigModuleNames]

  httpTransport <- configureTransport verbosity [] Nothing
  skeleton <- runRebuild projectRoot $
    readProjectFilesConfig verbosity defaultProjectFileParser httpTransport distDirLayout
  let unlockedProjectConfig =
        instantiateProjectConfigSkeletonWithCompiler
          operatingSystem
          architecture
          (compilerInfo (compiler description))
          mempty
          skeleton

  -- cabal would clone a source-repository-package. The lock file's
  -- hash makes its source the output of a derivation, so it is a
  -- package in a directory here.
  lockedRepositories <- either fail pure . parseRepositoryLines . T.pack =<< getEnv "sourceRepositories"
  repositoryDirectories <- fmap concat $ for (projectPackagesRepo unlockedProjectConfig) $ \repository ->
    case srpTag repository >>= \tag -> Map.lookup (srpLocation repository, tag) lockedRepositories of
      Nothing -> fail $
        "the lock file does not have the source-repository-package "
          <> T.unpack (srpLocation repository)
          <> maybe " (which has no tag)" (\tag -> " at " <> T.unpack tag) (srpTag repository)
      Just directory -> pure $ case srpSubdir repository of
        [] -> [T.pack directory]
        subdirectories -> [T.pack (directory </> subdirectory) | subdirectory <- subdirectories]
  let projectConfig = unlockedProjectConfig
        { projectPackages = projectPackages unlockedProjectConfig <> repositoryDirectories
        , projectPackagesRepo = []
        }

  localPackages <- runRebuild projectRoot $ do
    locations <- findProjectPackages distDirLayout projectConfig
    fetchAndReadSourcePackages
      verbosity
      distDirLayout
      (Just (compiler description))
      (projectConfigShared projectConfig)
      (projectConfigBuildOnly projectConfig)
      locations

  let toolchain =
        BuildBackendToolchain
          { toolchainCompiler = compiler description
          , toolchainPlatform = platform description
          , toolchainProgramDb = programDb description
          , toolchainGlobalPackages = installedPackages description
          , toolchainPkgConfigDb = pkgConfigDb
          }

  solverPlan <-
    foldProgress
      (\message rest -> debugNoWrap verbosity message >> rest)
      (\failure -> fail $ "cabal could not resolve the project's dependencies:\n" <> failure)
      pure
      $ solveProjectPlan
        verbosity
        (toolchainCompiler toolchain)
        (toolchainPlatform toolchain)
        (toolchainGlobalPackages toolchain)
        (maybe SourcePackageDb{packageIndex = mempty, packagePreferences = mempty} sourcePackages index)
        (toolchainPkgConfigDb toolchain)
        projectConfig
        localPackages

  installDirTemplates <- defaultInstallDirs (compilerFlavor (toolchainCompiler toolchain)) True False
  (elaboratedPlan, elaboratedShared) <-
    runLogProgress verbosity $
      elaborateProjectPlan
        verbosity
        distDirLayout
        -- The plan is not for cabal's store: the derivations that build
        -- its units choose their own install directories.
        Nothing
        installDirTemplates
        (toolchainCompiler toolchain)
        (toolchainPlatform toolchain)
        (toolchainProgramDb toolchain)
        (toolchainPkgConfigDb toolchain)
        (maybe Map.empty sourceHashes index)
        projectConfig
        solverPlan
        localPackages

  LBS.writeFile outputPath $ Binary.encode (elaboratedPlan, elaboratedShared)
