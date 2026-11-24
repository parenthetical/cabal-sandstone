-- | The builder of the project derivation. It reads cabal's plan and
-- writes one unit plan derivation per unit, and a derivation that
-- links the installed units of the project's packages into one
-- directory. That last derivation is its output.
module CabalSandstone.Project
  ( projectBuilder
  , packageSourceLines
  ) where

import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.State (StateT, evalStateT, gets, modify)
import Data.ByteString.Lazy qualified as LBS
import Data.Functor.Identity (runIdentity)
import Distribution.Client.HashValue (showHashValue)
import Data.List qualified as List
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Vector qualified as V
import Distribution.Client.InstallPlan qualified as InstallPlan
import Distribution.Client.ProjectPlanning
import Distribution.Client.ProjectPlanning.Types
import Distribution.Client.Setup (filterConfigureFlags)
import Distribution.Client.Types (GenericReadyPackage (ReadyPackage), PackageLocation (..))
import Distribution.Package (mkPackageName, packageName, packageVersion)
import Distribution.Solver.Types.OptionalStanza (OptionalStanza (..), optStanzaLookup)
import Distribution.Types.ComponentName (ComponentName (..))
import Distribution.Types.LibraryName (LibraryName (..))
import Distribution.Types.MungedPackageName (MungedPackageName (..))
import Distribution.Client.Types.ConfiguredId (ConfiguredId (confInstId))
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Command (commandShowOptions)
import Distribution.Simple.PackageIndex (lookupPackageName)
import Distribution.Simple.Program.Db (defaultProgramDb)
import Distribution.Simple.Setup (CommonSetupFlags (..), ConfigFlags (..), configureCommand)
import Distribution.Types.UnitId (UnitId, newSimpleUnitId)
import Distribution.Utils.Path (makeSymbolicPath)
import Distribution.Version (Version)
import System.Environment (getEnv)
import System.FilePath (dropTrailingPathSeparator, makeRelative, normalise, (</>))
import System.Nix.Derivation
import System.Nix.StorePath

import Sandstone.CompileModules (shellQuote, storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, out, outputsFromList)
import System.Nix.Placeholder (createPlaceholder, renderPlaceholder)

import CabalSandstone.CompilerDescription (CompilerDescription (installedPackages), builderVerbosity, readCompilerDescription)
import CabalSandstone.Derivations
import CabalSandstone.PackageIndex (hackageTarballUrl)
import CabalSandstone.PackageSource
import CabalSandstone.ProjectPlan
import CabalSandstone.Tools
import CabalSandstone.UnitPlan (DependencyUnit (..), SetupDependencies (..), unitPlanEnvironment)

-- | The source directory in the store of each package of the project,
-- by the package's directory relative to the project root, as the
-- value of an environment variable.
packageSourceLines :: [(FilePath, StorePath)] -> Text
packageSourceLines sources =
  argumentLines [T.pack directory <> "\t" <> renderStorePath source | (directory, source) <- sources]

parsePackageSources :: Text -> Either String (Map FilePath StorePath)
parsePackageSources text = Map.fromList <$> traverse parseLine (fromArgumentLines text)
  where
    parseLine line = case T.splitOn "\t" line of
      [directory, source] -> (,) (T.unpack directory) <$> parseStorePath source
      _ -> Left $ "not a package source: " <> T.unpack line

type UnitPlanDerivations = Map UnitId StorePath

projectBuilder :: IO ()
projectBuilder = do
  ProjectPlan{installPlan, sharedConfig} <- readProjectPlan =<< getEnv "plan"
  description <- readCompilerDescription =<< getEnv "compilerDescription"
  projectRoot <- getEnv "projectDescription"
  packageSources <- either fail pure . parsePackageSources . T.pack =<< getEnv "packageSources"
  ghc <- either fail pure . parseStorePath . T.pack =<< getEnv "ghc"
  systemDependencies <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "systemDependencies"
  tools <- toolsFromEnvironment id
  program <- builderProgramFromExecutable
  scratchDirectory <- getEnv "NIX_BUILD_TOP"
  projectDerivationName <- T.pack <$> getEnv "name"
  linksName <- case T.stripSuffix ".drv" projectDerivationName of
    Nothing -> fail $ "the name of a project derivation must end in .drv, because its output is a derivation: " <> show projectDerivationName
    Just name -> pure name

  -- The Setup programs are compiled against the Cabal library that
  -- comes with the compiler, which can be older than the one that made
  -- the plan.
  setupCabalVersion <- case lookupPackageName (installedPackages description) (mkPackageName "Cabal") of
    [] -> fail "the compiler's package database does not have the Cabal library"
    versions -> pure $ maximum $ map fst versions

  let configuredUnits = Map.fromList
        [ (elabUnitId unit, unit)
        | InstallPlan.Configured unit <- InstallPlan.toList installPlan
        ]

      -- Every configured unit that the given unit needs installed,
      -- directly or not.
      dependencyClosure :: UnitId -> [UnitId]
      dependencyClosure unitId = List.nub $ concatMap withDependencies (directDependencies unitId)
        where
          withDependencies dependency = dependency : dependencyClosure dependency
          directDependencies of' = case Map.lookup of' configuredUnits of
            Nothing -> []
            Just unit -> filter (`Map.member` configuredUnits) (elabOrderLibDependencies unit <> elabOrderExeDependencies unit)

      -- A unit's source directory, and the store object or derivation
      -- output that it is in.
      sourceOf unit = case elabPkgSourceLocation unit of
        LocalUnpackedPackage directory
          | projectRoot `List.isPrefixOf` directory ->
              let relative = dropTrailingPathSeparator (normalise (makeRelative projectRoot directory))
              in case Map.lookup relative packageSources of
                Just source -> pure (opaque source, renderStorePath source)
                Nothing -> fail $ "the project description does not have the source of the package in " <> relative
          -- A package of a locked source-repository-package.
          | otherwise -> do
              repository <- either fail pure (storeObjectOf (T.pack directory))
              pure (opaque repository, T.pack (dropTrailingPathSeparator (normalise directory)))
        RepoTarballPackage _ packageId _ -> do
          sha256 <- case elabPkgSourceHash unit of
            Just hash -> pure (T.pack (showHashValue hash))
            Nothing -> fail $ "the plan does not have the hash of the source of " <> prettyShow packageId
          (tarball, _) <- either fail pure $
            tarballDerivation (T.pack (prettyShow packageId) <> ".tar.gz") (T.pack (hackageTarballUrl packageId)) sha256
          Right fetchTarballDerivation <- insertDerivation remoteStoreOps tarball
          cabalFile <- case elabPkgDescriptionOverride unit of
            Nothing -> pure Nothing
            Just contents -> do
              let file = scratchDirectory </> prettyShow packageId <> ".cabal"
              liftIO $ LBS.writeFile file contents
              Right inserted <- insertFileFromPath remoteStoreOps file (T.pack (prettyShow packageId) <> ".cabal")
              pure (Just inserted)
          Right unpackDerivation <- insertDerivation remoteStoreOps $
            builderDerivation program tools (T.pack (prettyShow packageId) <> "-source") ValueOutput ["builder", "unpack-source"]
              ([built (opaque fetchTarballDerivation)] <> maybe [] (pure . opaque) cabalFile)
              (unpackSourceEnvironment (rendered (built (opaque fetchTarballDerivation))) (renderStorePath <$> cabalFile))
          let unpacked = built (opaque unpackDerivation)
          pure (unpacked, rendered unpacked)
        _ -> fail $ "the source location of this unit is not supported yet: " <> prettyShow (elabUnitId unit)

      -- What @cabal build all@ builds: the libraries and executables of
      -- the packages in the project's directory, and their test suites
      -- and benchmarks when the project turns those on. The plan also
      -- has the test suites that are not turned on.
      isProjectTarget unit =
        elabLocalToProject unit
          && isInProjectDirectory unit
          && case componentNameOf unit of
            Just (CTestName _) -> optStanzaLookup TestStanzas (elabStanzasRequested unit) == Just True
            Just (CBenchName _) -> optStanzaLookup BenchStanzas (elabStanzasRequested unit) == Just True
            _ -> True
      isInProjectDirectory unit = case elabPkgSourceLocation unit of
        LocalUnpackedPackage directory -> projectRoot `List.isPrefixOf` directory
        _ -> False
      componentNameOf unit = case elabPkgOrComp unit of
        ElabComponent component -> compComponentName component
        ElabPackage _ -> Nothing

      unitPlanDerivation :: UnitId -> StateT UnitPlanDerivations BuilderRpcM StorePath
      unitPlanDerivation unitId = do
        known <- gets (Map.lookup unitId)
        case (known, Map.lookup unitId configuredUnits) of
          (Just derivation, _) -> pure derivation
          (Nothing, Nothing) -> fail $ "not a configured unit of the plan: " <> prettyShow unitId
          (Nothing, Just unit) -> do
            let libraryDependencies =
                  [ dependency
                  | dependency <- dependencyClosure unitId
                  , Just dependencyUnit <- [Map.lookup dependency configuredUnits]
                  , elabRequiresRegistration dependencyUnit
                  ]
            dependencyDerivations <- traverse unitPlanDerivation libraryDependencies
            -- The unit's plan derivation runs these tools too, so it has
            -- to wait for them.
            buildToolDerivations <- traverse unitPlanDerivation
              (filter (`Map.member` configuredUnits) (elabOrderExeDependencies unit))
            -- The packages of a custom Setup.hs's setup-depends, and what
            -- they depend on, are installed before it is compiled.
            let setupUnitIds = [newSimpleUnitId (confInstId dependency) | (dependency, _) <- elabSetupDependencies unit]
                setupUnits = List.nub
                  [ needed
                  | direct <- filter (`Map.member` configuredUnits) setupUnitIds
                  , needed <- direct : dependencyClosure direct
                  , Just neededUnit <- [Map.lookup needed configuredUnits]
                  , elabRequiresRegistration neededUnit
                  ]
            setupDerivations <- traverse unitPlanDerivation setupUnits
            (source, sourceDirectory) <- lift $ sourceOf unit
            let unitName = unitText unitId
                planOutput outputName derivation = builtOutput outputName (opaque derivation)
                dependencies =
                  [ DependencyUnit
                      { dependencyName = unitText dependency
                      , dependencyRegistrationPath = rendered (planOutput registrationOutput derivation)
                      , dependencyModuleMapPath = rendered (planOutput modulesOutput derivation)
                      , dependencyPlan = derivation
                      }
                  | (dependency, derivation) <- zip libraryDependencies dependencyDerivations
                  ]
                isLibrary = elabRequiresRegistration unit
                installedBuildTools = map (built . built . opaque) buildToolDerivations
                installedSetupPackages = map (built . built . opaque) setupDerivations
            Right derivation <- lift $ insertDerivation remoteStoreOps $
              builderDerivation program tools (unitName <> ".drv")
                (DerivationOutput (if isLibrary then [registrationOutput, modulesOutput] else []))
                ["builder", "unit-plan"]
                ( [opaque ghc, source]
                    <> map opaque systemDependencies
                    <> concat
                      [ [planOutput registrationOutput dependency, planOutput modulesOutput dependency]
                      | dependency <- dependencyDerivations
                      ]
                    <> installedBuildTools
                    <> installedSetupPackages
                )
                (unitPlanEnvironment
                  (renderStorePath ghc)
                  sourceDirectory
                  (map T.pack $ configureArguments setupCabalVersion installPlan sharedConfig unit)
                  dependencies
                  (map rendered installedBuildTools)
                  (map renderStorePath systemDependencies)
                  SetupDependencies
                    { setupPackageIds = map unitText setupUnitIds
                    , setupInstalledPackages = map rendered installedSetupPackages
                    }
                  (if isLibrary then Just (registrationFields unit) else Nothing))
            liftIO $ T.putStrLn $ "unit " <> unitName <> ": " <> renderStorePath derivation
            modify $ Map.insert unitId derivation
            pure derivation

  socketPath <- builderSocketPath
  linksDerivationOrError <- runBuilderRpc socketPath $ do
    let projectUnits = [unitId | (unitId, unit) <- Map.toList configuredUnits, isProjectTarget unit]
    unitDerivations <- flip evalStateT Map.empty $
      traverse (\unitId -> (,) unitId <$> unitPlanDerivation unitId) projectUnits

    let installedUnits = [(unitId, built (built (opaque derivation))) | (unitId, derivation) <- unitDerivations]
    Right linksDerivation <- insertDerivation remoteStoreOps $ Derivation
      { name = bad linksName
      , outputs = outputsFromList [out]
      , inputs = foldMap derivationInputsFromSingleDerivedPath $
          [opaque (bash tools), opaque (coreutils tools)] <> map snd installedUnits
      , platform = "x86_64-linux"
      , builder = renderStorePath (bash tools) <> "/bin/bash"
      , args = V.fromList
          [ "-c"
          , T.intercalate ";" $
              ["set -eu", "mkdir -p $out"]
                <> [ "ln -s " <> rendered installed <> " $out/" <> shellQuote (unitText unitId)
                   | (unitId, installed) <- installedUnits
                   ]
          ]
      , env = Map.fromList
          [ ("out", renderPlaceholder $ createPlaceholder out)
          , ("PATH", renderStorePath (coreutils tools) <> "/bin")
          ]
      }
    registerOutput linksDerivation out
    pure linksDerivation

  linksDerivation <- either (fail . show) pure linksDerivationOrError
  T.putStrLn $ "project: " <> renderStorePath linksDerivation

-- | The arguments of @Setup configure@ for a unit, from cabal's plan.
-- The package databases, the install directories and the build
-- directory are left out: the unit plan derivation chooses them.
configureArguments :: Version -> ElaboratedInstallPlan -> ElaboratedSharedConfig -> ElaboratedConfiguredPackage -> [String]
configureArguments compilerCabalVersion plan shared unit =
  commandShowOptions (configureCommand defaultProgramDb) (filterConfigureFlags withoutPaths setupCabalVersion)
    <> setupHsConfigureArgs unit
  where
    planFlags = runIdentity $
      setupHsConfigureFlags
        (pure . makeSymbolicPath)
        plan
        (ReadyPackage unit)
        shared
        (setupHsCommonFlags builderVerbosity Nothing (makeSymbolicPath "dist") [] False)
    -- A Setup.hs with setup-depends is compiled against the Cabal library
    -- that the plan chose for it, the others against the compiler's.
    setupCabalVersion = case elabSetupScriptStyle unit of
      SetupCustomExplicitDeps -> setupCliVersion (elabSetupScriptCliVersion unit)
      _ -> compilerCabalVersion
    withoutPaths = planFlags
      { configPackageDBs = []
      , configInstallDirs = mempty
      , configCommonFlags = (configCommonFlags planFlags)
          { setupDistPref = mempty
          , setupVerbosity = mempty
          }
      }

unitText :: UnitId -> Text
unitText = storeNameify . T.pack . prettyShow

-- | The fields of a library unit's package database entry that the
-- plan states. The unit plan derivation adds the modules.
registrationFields :: ElaboratedConfiguredPackage -> Text
registrationFields unit = T.unlines $
  [ "name: " <> T.pack (prettyShow (MungedPackageName (packageName unit) libraryName))
  , "version: " <> T.pack (prettyShow (packageVersion unit))
  , "visibility: public"
  , "id: " <> T.pack (prettyShow (elabUnitId unit))
  , "key: " <> T.pack (prettyShow (elabUnitId unit))
  , "depends: " <> T.unwords [T.pack (prettyShow (confInstId dependency)) | (dependency, _) <- elabLibDependencies unit]
  ]
    <> case libraryName of
      LMainLibName -> []
      LSubLibName name ->
        [ "package-name: " <> T.pack (prettyShow (packageName unit))
        , "lib-name: " <> T.pack (prettyShow name)
        ]
  where
    libraryName = case elabPkgOrComp unit of
      ElabComponent component | Just (CLibName name) <- compComponentName component -> name
      _ -> LMainLibName
