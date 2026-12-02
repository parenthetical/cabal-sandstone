{-# LANGUAGE PatternSynonyms #-}
-- | The builder of the project derivation. It reads cabal's plan and
-- writes a derivation per unit, and a derivation that links the
-- installed units of the project's packages into one directory. That
-- last derivation is its output.
--
-- A component of a package with @build-type: Simple@ gets a unit plan
-- derivation, which compiles the unit per module. Any other unit gets an
-- install derivation that builds it whole with the package's @Setup.hs@,
-- because that program can do anything when it builds.
module CabalSandstone.Project
  ( projectBuilder
  , libraryOutputsFor
  , packageSourceLines
  , unitText
  ) where

import Control.Monad (mfilter)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.State (StateT, evalStateT, gets, modify)
import Data.Maybe (isNothing)
import Data.ByteString.Lazy qualified as LBS
import Data.Functor.Identity (runIdentity)
import Distribution.Client.HashValue (showHashValue)
import Data.List qualified as List
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Traversable (for)
import Data.Vector qualified as V
import Distribution.Client.ProjectPlanning
import Distribution.Client.ProjectPlanning.Types
import Distribution.Client.Setup (filterConfigureFlags, filterHaddockArgs, filterHaddockFlags)
import Distribution.Client.Types (GenericReadyPackage (ReadyPackage), PackageLocation (..))
import Distribution.Package (mkPackageName, packageId, packageName, packageVersion)
import Distribution.PackageDescription
  ( BuildInfo (extraLibs, installIncludes)
  , BuildType (Configure, Simple)
  , Library (libBuildInfo)
  , PackageDescription
  , packageComponents
  , enabledBuildInfos
  , enabledComponents
  , lookupComponent
  , packageComponents
  )
import Distribution.Types.Component (Component (CLib), componentBuildInfo, componentName)
import Distribution.Solver.Types.ComponentPlan (PlanNodeKey)
import Distribution.Solver.Types.OptionalStanza (OptionalStanza (..), optStanzaLookup)
import Distribution.Types.ComponentName (ComponentName (..))
import Distribution.Types.LibraryName (LibraryName (..))
import Distribution.Types.MungedPackageName (MungedPackageName (..))
import Distribution.Client.Types.ConfiguredId (ConfiguredId (confCompName, confInstId, confSrcId))
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Command (commandShowOptions)
import Distribution.Simple.PackageIndex (lookupPackageName)
import Distribution.Simple.Program.Db (defaultProgramDb)
import Distribution.InstalledPackageInfo (showInstalledPackageInfo)
import Distribution.InstalledPackageInfo qualified as IPI
import Distribution.Simple.Compiler (Compiler)
import Distribution.Simple.Configure (addExtraIncludeLibDirsFromConfigFlags, computeCompatPackageKey)
import Distribution.Simple.Flag (pattern Flag, pattern NoFlag)
import Distribution.Simple.Register (libraryInstalledPackageInfo, plannedInstalledPackageInfo)
import Distribution.Types.AbiHash (mkAbiHash)
import Distribution.Types.ComponentLocalBuildInfo (ComponentLocalBuildInfo (..))
import Distribution.Types.MungedPackageId (computeCompatPackageId)
import Distribution.Simple.Setup (CommonSetupFlags (..), ConfigFlags (..), HaddockFlags (..), configureCommand, haddockCommand)
import Distribution.Utils.NubList (fromNubList, toNubList)
import Distribution.Backpack (OpenModule (..), abstractUnitId)
import Distribution.Backpack.ModuleShape (ModuleShape (modShapeProvides))
import Distribution.Types.UnitId (UnitId, mkUnitId, newSimpleUnitId)
import Distribution.Utils.Path (getSymbolicPath, makeSymbolicPath)
import Distribution.Version (Version)
import System.Environment (getEnv, lookupEnv)
import System.FilePath (dropTrailingPathSeparator, makeRelative, normalise, (</>))
import System.Nix.DerivedPath (SingleDerivedPath)
import System.Nix.StorePath
import Sandstone.StringContext

import Sandstone.CompileModules (shellQuote, storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, bashBuilderScript, out, outputsFromList)
import System.Nix.Placeholder (createPlaceholder, renderPlaceholder)

import CabalSandstone.BuildSpec
import CabalSandstone.CompilerDescription (CompilerDescription (installedPackages), builderVerbosity, readCompilerDescription)
import CabalSandstone.Derivations
import CabalSandstone.LibraryMap
import CabalSandstone.ModuleMap (plannedInterfaceDirectory)
import CabalSandstone.PackageDatabase (packageDatabaseEnvironment)
import CabalSandstone.PackageIndex (hackageTarballUrl)
import CabalSandstone.PackageSource
import CabalSandstone.PackageSkeleton (copySkeleton)
import CabalSandstone.PkgConfigMap
import CabalSandstone.ProjectPlan
import CabalSandstone.Tools
import CabalSandstone.InstallUnit
import CabalSandstone.UnitPlan
  ( ConfigureUnitInputs (..)
  , PlannedDependency (..)
  , UnitPlanInputs (..)
  , configureUnitEnvironment
  , unitPlanEnvironment
  )

-- | The source in the store of each package of the project, by where the
-- plan has it, as the value of an environment variable. That is the
-- package's directory relative to the project root, or for a plan that
-- cabal made outside a derivation, the package's directory or the sdist
-- tarball of a source-repository-package.
packageSourceLines :: [(FilePath, StorePath)] -> ContextText
packageSourceLines sources =
  argumentLines [textWithoutContext (T.pack directory <> "\t") <> renderStorePath source | (directory, source) <- sources]

parsePackageSources :: Text -> Either String (Map FilePath StorePath)
parsePackageSources text = Map.fromList <$> traverse parseLine (fromArgumentLines text)
  where
    parseLine line = case T.splitOn "\t" line of
      [directory, source] -> (,) (T.unpack directory) <$> parseStorePath source
      _ -> Left $ "not a package source: " <> T.unpack line

data UnitDerivation
  = -- | A unit plan derivation, whose output is the unit's install
    -- derivation, and for a library its package database entry from
    -- before it's built.
    UnitPlanDerivation StorePath (Maybe SingleDerivedPath)
  | InstallDerivation StorePath

installedUnit :: UnitDerivation -> SingleDerivedPath
installedUnit = \case
  UnitPlanDerivation plan _ -> built (built (opaque plan))
  InstallDerivation install -> built (opaque install)

unitDerivationPath :: UnitDerivation -> StorePath
unitDerivationPath = \case
  UnitPlanDerivation plan _ -> plan
  InstallDerivation install -> install

type UnitDerivations = Map PlanNodeKey UnitDerivation

-- | Simple or Configure for a component that cabal-install configures
-- in-process, so that its modules can be built separately. 'Nothing' for a
-- unit built whole. Backpack's units with signatures and their
-- instantiations are built whole, since compile derivations don't
-- typecheck signatures or write their interfaces.
perModuleBuildType :: ElaboratedConfiguredPackage -> Maybe BuildType
perModuleBuildType unit = case elabPkgOrComp unit of
  ElabPackage _ -> Nothing
  ElabComponent _
    | usesBackpackSignatures -> Nothing
    | otherwise -> mfilter (`elem` [Simple, Configure]) (inLibraryBuildTypeOf unit)
  where
    usesBackpackSignatures =
      not (Map.null (elabLinkedInstantiatedWith unit)) || not (Map.null (elabInstantiatedWith unit))

isBuiltWhole :: ElaboratedConfiguredPackage -> Bool
isBuiltWhole = isNothing . perModuleBuildType

projectBuilder :: IO ()
projectBuilder = do
  ProjectPlan{componentPlan, installPlan, sharedConfig} <- readProjectPlan =<< getEnv "plan"
  BuildPlan{buildPlanSpecs, buildPlanKeysByUnitId} <- either fail pure $ makeBuildPlan componentPlan installPlan
  description <- readCompilerDescription =<< getEnv "compilerDescription"
  -- Empty for a plan that cabal made outside a derivation. Its local
  -- packages are in directories outside the store.
  projectRoot <- getEnv "projectDescription"
  packageSources <- either fail pure . parsePackageSources . T.pack =<< getEnv "packageSources"
  -- The units to link, when they aren't the project's targets.
  requestedUnits <- maybe [] (map (mkUnitId . T.unpack) . fromArgumentLines . T.pack) <$> lookupEnv "units"
  ghc <- either fail pure . parseStorePath . T.pack =<< getEnv "ghc"
  systemDependencies <- traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv "systemDependencies"
  -- Empty without a map.
  pkgConfigMapPath <- getEnv "pkgConfigMap"
  pkgConfigMap <-
    if null pkgConfigMapPath
      then pure Nothing
      else Just <$> ((,) <$> either fail pure (parseStorePath (T.pack pkgConfigMapPath)) <*> readPkgConfigMap pkgConfigMapPath)
  -- Empty without a map.
  libraryMapPath <- getEnv "libraryMap"
  maybeLibraryMap <- if null libraryMapPath then pure Nothing else Just <$> readLibraryMap libraryMapPath
  tools <- toolsFromEnvironment id
  builders <- buildersOfBuilder ProjectBuilder
  scratchDirectory <- getEnv "NIX_BUILD_TOP"
  projectDerivationName <- T.pack <$> getEnv "name"
  linksName <- case T.stripSuffix ".drv" projectDerivationName of
    Nothing -> fail $ "the name of a project derivation must end in .drv, because its output is a derivation: " <> show projectDerivationName
    Just name -> pure name

  -- A Setup.hs without setup-depends is compiled against the Cabal
  -- library that comes with the compiler, which can be older than the
  -- one that made the plan.
  compilerCabalVersion <- case lookupPackageName (installedPackages description) (mkPackageName "Cabal") of
    [] -> fail "the compiler's package database does not have the Cabal library"
    versions -> pure $ maximum $ map fst versions

  -- A plan from cabal marks the units that it finds installed. Their
  -- derivations are written all the same, and Nix finds them built.
  let configuredNodes = buildPlanSpecs

      unitIdOf nodeKey = buildSpecUnitId (configuredNodes Map.! nodeKey)
      nodeKeyOf unitId = Map.findWithDefault (error ("not a source unit of the plan: " ++ prettyShow unitId)) unitId buildPlanKeysByUnitId

      -- Every configured node that the given node needs installed,
      -- directly or not. The lazy map keeps each node's closure, built
      -- from those of its dependencies; a plain recursion takes time in
      -- the number of paths through the plan.
      dependencyClosures :: Map PlanNodeKey [PlanNodeKey]
      dependencyClosures = Map.map closureOf configuredNodes
        where
          closureOf spec = List.nub $ concatMap withDependencies $
            filter (`Map.member` configuredNodes) (buildSpecDependencies spec)
          withDependencies dependency = dependency : dependencyClosure dependency
      dependencyClosure :: PlanNodeKey -> [PlanNodeKey]
      dependencyClosure nodeKey = Map.findWithDefault [] nodeKey dependencyClosures

      -- A unit's source directory, with the store object or derivation
      -- output that it is in as context, and its skeleton.
      sourceOf unit = case elabPkgSourceLocation unit of
        LocalUnpackedPackage directory
          | Just source <- Map.lookup (packageSourceKey directory) packageSources -> do
              skeleton <- writeSkeleton unit (contextText (renderStorePath source))
              pure (renderStorePath source, skeleton)
          | null projectRoot || projectRoot `List.isPrefixOf` directory ->
              fail $ "the project does not have the source of the package in " <> packageSourceKey directory
          -- A package of a locked source-repository-package.
          | otherwise -> do
              let packageDirectory = T.pack (dropTrailingPathSeparator (normalise directory))
              packageDirectoryText <- either fail pure (pathInStoreText packageDirectory)
              skeleton <- writeSkeleton unit packageDirectory
              pure (packageDirectoryText, skeleton)
        RepoTarballPackage _ tarballPackageId _ -> do
          sha256 <- case elabPkgSourceHash unit of
            Just hash -> pure (T.pack (showHashValue hash))
            Nothing -> fail $ "the plan does not have the hash of the source of " <> prettyShow tarballPackageId
          (tarball, _) <- either fail pure $
            tarballDerivation (T.pack (prettyShow tarballPackageId) <> ".tar.gz") (T.pack (hackageTarballUrl tarballPackageId)) sha256
          Right fetchTarballDerivation <- insertDerivation remoteStoreOps tarball
          unpackTarball unit (built (opaque fetchTarballDerivation))
        -- cabal writes an sdist for install and source-repository-package
        -- targets, and fetches remote tarballs. The backend adds them to the
        -- store.
        LocalTarballPackage tarballPath
          | Just tarball <- Map.lookup (packageSourceKey tarballPath) packageSources ->
              unpackTarball unit (opaque tarball)
        RemoteTarballPackage _ (Just tarballPath)
          | Just tarball <- Map.lookup (packageSourceKey tarballPath) packageSources ->
              unpackTarball unit (opaque tarball)
        RemoteSourceRepoPackage _ (Just tarballPath)
          | Just tarball <- Map.lookup (packageSourceKey tarballPath) packageSources ->
              unpackTarball unit (opaque tarball)
        _ -> fail $ "the source location of this unit is not supported yet: " <> prettyShow (elabUnitId unit)

      unpackTarball unit tarball = do
        let name = prettyShow (packageId unit)
        cabalFile <- case elabPkgDescriptionOverride unit of
          Nothing -> pure Nothing
          Just contents -> do
            let file = scratchDirectory </> name <> ".cabal"
            liftIO $ LBS.writeFile file contents
            Right inserted <- insertFileFromPath remoteStoreOps file (T.pack name <> ".cabal")
            pure (Just inserted)
        Right unpackDerivation <- insertDerivation remoteStoreOps $
          builderDerivation builders tools (T.pack name <> "-source") ValueOutput UnpackSourceBuilder
            (unpackSourceEnvironment (rendered tarball) (renderStorePath <$> cabalFile))
        let unpacked = built (opaque unpackDerivation)
        -- The unpacked source isn't an input of this derivation, so a
        -- derivation of its own writes the skeleton.
        Right skeletonDerivation <- insertDerivation remoteStoreOps $
          builderDerivation builders tools (T.pack name <> "-skeleton")
            ValueOutput PackageSkeletonBuilder [("source", rendered unpacked)]
        pure (rendered unpacked, built (opaque skeletonDerivation))

      packageSourceKey directory
        | null projectRoot = dropTrailingPathSeparator (normalise directory)
        | otherwise = dropTrailingPathSeparator (normalise (makeRelative projectRoot directory))

      -- Only for packages whose source is an input of this derivation.
      -- Content-addressed, so a module edit leaves its store path unchanged.
      writeSkeleton unit packageDirectory = do
        let name = prettyShow (packageId unit)
            skeletonDirectory = scratchDirectory </> "skeleton-" <> prettyShow (elabUnitId unit)
        liftIO $ copySkeleton (T.unpack packageDirectory) skeletonDirectory
        Right skeleton <- insertFileFromPath remoteStoreOps skeletonDirectory (storeNameify (T.pack name) <> "-skeleton")
        pure (opaque skeleton)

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

      -- The files that list the pkg-config directories of a unit's
      -- pkg-config modules, and pkg-config itself when it has any.
      pkgConfigInputsOf unit = case map (T.pack . prettyShow . fst) (elabPkgConfigDependencies unit) of
        [] -> pure ([], [])
        moduleNames -> case pkgConfigMap of
          Nothing -> fail $ prettyShow (elabUnitId unit) <> " depends on pkg-config modules, and there is no pkg-config map"
          Just (mapFile, PkgConfigMap{pkgConfigProgram, pkgConfigModules}) -> do
            directoryLists <- for moduleNames $ \moduleName -> case Map.lookup moduleName pkgConfigModules of
              Nothing -> fail $ "the pkg-config map doesn't have " <> T.unpack moduleName <> ", which " <> prettyShow (elabUnitId unit) <> " depends on"
              Just module' -> do
                Right resolver <- insertDerivation remoteStoreOps (pkgConfigResolver builders tools mapFile pkgConfigProgram moduleName module')
                pure (resolvedPkgConfigDirectories resolver)
            pure ([pkgConfigProgram], directoryLists)

      libraryOutputsOfUnit unit = foldMap (`libraryOutputsFor` unit) maybeLibraryMap

      unitDerivation :: PlanNodeKey -> StateT UnitDerivations BuilderRpcM UnitDerivation
      unitDerivation nodeKey = do
        known <- gets (Map.lookup nodeKey)
        case (known, Map.lookup nodeKey configuredNodes) of
          (Just derivation, _) -> pure derivation
          (Nothing, Nothing) -> fail $ "not a configured node of the plan: " <> show nodeKey
          (Nothing, Just spec) -> do
            let unit = buildSpecUnit spec
                unitId = buildSpecUnitId spec
                libraryDependencies =
                  [ unitIdOf dependency
                  | dependency <- dependencyClosure nodeKey
                  , Just dependencySpec <- [Map.lookup dependency configuredNodes]
                  , elabRequiresRegistration (buildSpecUnit dependencySpec)
                  ]
            dependencyDerivations <- traverse (unitDerivation . nodeKeyOf) libraryDependencies
            -- The unit's plan derivation runs these tools too, so it has
            -- to wait for them.
            buildToolDerivations <- traverse unitDerivation
              (filter (`Map.member` configuredNodes) (buildSpecExeDependencies spec))
            -- The packages of a custom Setup.hs's setup-depends, and what
            -- they depend on, are installed before it is compiled.
            let setupDependencies = buildSpecSetupDependencies spec
                setupPackageIds = map (unitText . newSimpleUnitId . confInstId . setupDependencyConfiguredId) setupDependencies
                setupUnits = List.nub
                  [ needed
                  | direct <- filter (`Map.member` configuredNodes) (map setupDependencyKey setupDependencies)
                  , needed <- direct : dependencyClosure direct
                  , Just neededSpec <- [Map.lookup needed configuredNodes]
                  , elabRequiresRegistration (buildSpecUnit neededSpec)
                  ]
            setupDerivations <- traverse unitDerivation setupUnits
            setupDatabase <-
              if null setupDependencies
                then pure Nothing
                else do
                  Right database <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools (unitText unitId <> "-setup-package-db") ValueOutput PackageDatabaseBuilder
                      (packageDatabaseEnvironment (renderStorePath ghc)
                        [rendered (installedUnit derivation) <> "/package.conf.d" | derivation <- setupDerivations])
                  pure (Just (rendered (built (opaque database))))
            (sourceDirectory, skeleton) <- lift $ sourceOf unit
            (pkgConfigTools, pkgConfigDirectoryLists) <- lift $ pkgConfigInputsOf unit
            let unitLibraryOutputs = libraryOutputsOfUnit unit
                libraryOutputInputs = List.nub (includeOutputs unitLibraryOutputs <> libraryOutputs unitLibraryOutputs)
                -- A configure script doesn't see Cabal's extra include and lib
                -- directories, so the library outputs also go on the search
                -- paths, as stdenv puts a build's inputs there.
                searchPathDependencies = map renderStorePath systemDependencies <> map rendered libraryOutputInputs
                unitName = unitText unitId
                ghcText = renderStorePath ghc
                planOutput outputName plan = builtOutput outputName (opaque plan)
                -- Wait for a library to be installed when it's built whole,
                -- so it has no module map. Also wait for its own
                -- dependencies, since the unit can't tell which of their
                -- interfaces an installed library's interfaces name.
                librariesToWaitFor = List.nub
                  [ needed
                  | awaited <- libraryDependencies
                  , let awaitedKey = nodeKeyOf awaited
                  , Just awaitedSpec <- [Map.lookup awaitedKey configuredNodes]
                  , isBuiltWhole (buildSpecUnit awaitedSpec)
                  , needed <- awaited : map unitIdOf (dependencyClosure awaitedKey)
                  ]
                dependenciesWithPlannedOutputs =
                  [ ( dependency
                    , derivation
                    , case derivation of
                        UnitPlanDerivation plan (Just registration)
                          | dependency `notElem` librariesToWaitFor -> Just (plan, registration)
                        _ -> Nothing
                    )
                  | (dependency, derivation) <- zip libraryDependencies dependencyDerivations
                  ]
                isLibrary = elabRequiresRegistration unit
                buildTools = map installedUnit buildToolDerivations <> pkgConfigTools <> programOutputs unitLibraryOutputs
                planArguments compatibility =
                  configureArguments compatibility installPlan sharedConfig unitLibraryOutputs unit
                haddockArguments :: ConfigureArgumentCompatibility -> [ContextText]
                haddockArguments compatibility
                  | null (elabHaddockTargets unit) = []
                  | otherwise =
                      map (textWithoutContext . T.pack) (render flagsWithoutPaths)
                        <> concat
                          [ [ContextText (T.pack argument) (textContext path) | argument <- render flagsWithPath]
                          | (path, flagsWithPath) <- [(pathWithStoreContext (T.pack path), flagsWithPath) | (path, flagsWithPath) <- haddockPaths]
                          ]
                        <> map (textWithoutContext . T.pack) compatibleTargets
                  where
                    render = commandShowOptions haddockCommand . compatibleFlags
                    compatibleFlags flags = case compatibility of
                      UnderstoodByThisProgram -> flags
                      UnderstoodByCabalVersion version -> filterHaddockFlags flags version
                    compatibleTargets = case compatibility of
                      UnderstoodByThisProgram -> setupHsHaddockArgs unit
                      UnderstoodByCabalVersion version -> filterHaddockArgs (setupHsHaddockArgs unit) version
                    (flagsWithoutPaths, haddockPaths) = separateHaddockPaths $
                      ( setupHsHaddockFlags unit sharedConfig
                          (setupHsCommonFlags builderVerbosity Nothing (makeSymbolicPath "dist") [] False)
                      )
                        { haddockOutputDir = NoFlag }
            -- The install derivation links against the installed
            -- dependencies, which the unit plan doesn't wait for.
            Right installedDatabase <- lift $ insertDerivation remoteStoreOps $
              builderDerivation builders tools (unitName <> "-package-db") ValueOutput PackageDatabaseBuilder
                (packageDatabaseEnvironment ghcText
                  [rendered (installedUnit dependencyDerivation) <> "/package.conf.d" | dependencyDerivation <- dependencyDerivations])
            derivation <- case perModuleBuildType unit of
                Nothing -> do
                  Right install <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools unitName ValueOutput InstallUnitBuilder
                      ( installEnvironment InstallInputs
                          { installGhc = ghcText
                          , installSource = sourceDirectory
                          , installConfiguration = ConfigureWith $
                              configureArgumentsFor unitName ghcText
                                (planArguments $ case inLibraryBuildTypeOf unit of
                                  Just _ -> UnderstoodByThisProgram
                                  Nothing -> UnderstoodByCabalVersion (setupCabalVersionOf compilerCabalVersion unit))
                                (rendered (built (opaque installedDatabase)))
                          , installCompiledModules = Nothing
                          , installCompiledSources = Nothing
                          , installInLibraryBuildType = inLibraryBuildTypeOf unit
                          , installSetupDependencies = SetupDependencies
                              { setupPackageIds
                              , setupPackageDatabase = setupDatabase
                              }
                          , installBuildTools = map rendered buildTools
                          , installPkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , installSystemDependencies = searchPathDependencies
                          , installIsRegistered = isLibrary
                          , installName = unitName
                          , installHaddockArguments = haddockArguments $ case inLibraryBuildTypeOf unit of
                              Just _ -> UnderstoodByThisProgram
                              Nothing -> UnderstoodByCabalVersion (setupCabalVersionOf compilerCabalVersion unit)
                          }
                      )
                  pure (InstallDerivation install)
                Just buildType -> do
                  Right plannedDatabase <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools (unitName <> "-planned-package-db") ValueOutput PackageDatabaseBuilder
                      (packageDatabaseEnvironment ghcText
                        [ maybe (rendered (installedUnit derivation) <> "/package.conf.d") (rendered . snd) planned
                        | (_, derivation, planned) <- dependenciesWithPlannedOutputs
                        ])
                  Right configureDerivation <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools (unitName <> "-configured")
                      (ValueOutputs (configurationOutput : if isLibrary then [registrationOutput, headersOutput] else []))
                      ConfigureUnitBuilder
                      ( configureUnitEnvironment ConfigureUnitInputs
                          { configureGhc = ghcText
                          , configureSkeleton = rendered skeleton
                          , configureInstallName = unitName
                          , configurePlanArguments = planArguments UnderstoodByThisProgram
                          , configurePackageDatabase = rendered (built (opaque plannedDatabase))
                          , configureBuildTools = map rendered buildTools
                          , configurePkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , configureSystemDependencies = searchPathDependencies
                          , configureBuildType = buildType
                          , configureRegistrationUnitName = if isLibrary then Just unitName else Nothing
                          }
                      )
                  -- Written from the plan when the plan knows its include
                  -- directories, so dependents configure without waiting for
                  -- this unit's configure derivation, and an edit finds it
                  -- built. It takes the include outputs that the entry names,
                  -- so they reach dependents' sandboxes.
                  plannedRegistration <-
                    if not isLibrary
                      then pure Nothing
                      else if getsIncludeDirectoriesWhenInstalled unit
                        then pure (Just (builtOutput registrationOutput (opaque configureDerivation)))
                        else do
                          entry <- either fail pure (plannedRegistrationEntry sharedConfig unitLibraryOutputs unit)
                          Right registration <- lift $ insertDerivation remoteStoreOps $
                            builderDerivation builders tools (unitName <> "-registration") ValueOutput PlannedRegistrationBuilder
                              [ ("unitName", textWithoutContext unitName)
                              , ("passAsFile", textWithoutContext "entry")
                              , ("entry", entry)
                              ]
                          pure (Just (built (opaque registration)))
                  let configured = built (opaque configureDerivation)
                  Right plan <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools (unitName <> ".drv")
                      (DerivationOutput (if isLibrary then [modulesOutput] else []))
                      UnitPlanBuilder
                      ( unitPlanEnvironment UnitPlanInputs
                          { unitGhc = ghcText
                          , unitSource = sourceDirectory
                          , unitSkeleton = rendered skeleton
                          , unitConfigured = rendered configured
                          , unitConfiguration = rendered (builtOutput configurationOutput (opaque configureDerivation))
                          , unitPlannedDependencies =
                              [ PlannedDependency (unitText dependency) (rendered (planOutput modulesOutput plan))
                              | (dependency, _, Just (plan, _)) <- dependenciesWithPlannedOutputs
                              ]
                          , unitPlannedPackageDatabase = rendered (built (opaque plannedDatabase))
                          , unitInstalledPackageDatabase = built (opaque installedDatabase)
                          , unitBuildTools = map rendered buildTools
                          , unitPkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , unitSystemDependencies = map renderStorePath systemDependencies
                          , unitLibraryOutputs = map rendered libraryOutputInputs
                          , unitIsLibrary = isLibrary
                          , unitBuildType = buildType
                          , unitHaddockArguments = haddockArguments UnderstoodByThisProgram
                          }
                      )
                  pure (UnitPlanDerivation plan plannedRegistration)
            liftIO $ T.putStrLn $ "unit " <> unitName <> ": " <> contextText (renderStorePath (unitDerivationPath derivation))
            modify $ Map.insert nodeKey derivation
            pure derivation

  connection <- builderStoreConnection
  linksDerivationOrError <- runBuilderRpc connection $ do
    projectUnits <- if null requestedUnits
      then pure [nodeKey | (nodeKey, spec) <- Map.toList configuredNodes, isProjectTarget (buildSpecUnit spec)]
      else for requestedUnits $ \unitId ->
        maybe (fail ("not a source unit of the plan: " <> prettyShow unitId)) pure (Map.lookup unitId buildPlanKeysByUnitId)
    unitDerivations <- flip evalStateT Map.empty $
      traverse (\nodeKey -> (,) nodeKey <$> unitDerivation nodeKey) projectUnits

    let installedUnits = [(unitIdOf nodeKey, installedUnit derivation) | (nodeKey, derivation) <- unitDerivations]
    Right linksDerivation <- insertDerivation remoteStoreOps $ ContextDerivation
      { contextDerivationName = bad linksName
      , contextDerivationOutputs = outputsFromList [out]
      , contextDerivationPlatform = "x86_64-linux"
      , contextDerivationBuilder = renderStorePath (bash tools) <> "/bin/bash"
      , contextDerivationArgs = V.fromList
          [ "-c"
          , bashBuilderScript $
              ["set -eu", "mkdir -p $out"]
                <> [ "ln -s " <> rendered installed <> textWithoutContext (" $out/" <> shellQuote (unitText unitId))
                   | (unitId, installed) <- installedUnits
                   ]
          ]
      , contextDerivationEnv = Map.fromList
          [ ("out", textWithoutContext $ renderPlaceholder $ createPlaceholder out)
          , ("PATH", renderStorePath (coreutils tools) <> "/bin")
          , disallowSubstitutes
          ]
      }
    registerOutput linksDerivation out
    pure linksDerivation

  linksDerivation <- either (fail . show) pure linksDerivationOrError
  T.putStrLn $ "project: " <> contextText (renderStorePath linksDerivation)

-- | Which program reads a unit's configure arguments.
data ConfigureArgumentCompatibility
  = -- | The Cabal library that this program is linked with, which made
    -- the plan too.
    UnderstoodByThisProgram
  | -- | A @Setup.hs@ compiled against the given version of the Cabal
    -- library, which doesn't have the options of later versions.
    UnderstoodByCabalVersion Version

-- | The build type whose hooks the install derivation runs with the Cabal
-- library in-process, as cabal-install does for a unit that doesn't use its
-- package's Setup.hs. 'Nothing' for a unit that does.
inLibraryBuildTypeOf :: ElaboratedConfiguredPackage -> Maybe BuildType
inLibraryBuildTypeOf unit = case elabSetupScriptStyle unit of
  SetupCustomExplicitDeps -> Nothing
  SetupCustomImplicitDeps -> Nothing
  SetupNonCustomExternalLib -> Just (elabSetupBuildType unit)
  SetupNonCustomInternalLib -> Just (elabSetupBuildType unit)

-- | A Setup.hs with setup-depends is compiled against the Cabal library
-- that the plan chose for it, the others against the compiler's.
setupCabalVersionOf :: Version -> ElaboratedConfiguredPackage -> Version
setupCabalVersionOf compilerCabalVersion unit = case elabSetupScriptStyle unit of
  SetupCustomExplicitDeps -> setupCliVersion (elabSetupScriptCliVersion unit)
  _ -> compilerCabalVersion

-- | The arguments of the configure command for a unit, from cabal's
-- plan, each with the context of the paths it names. The package
-- databases, the install directories and the build directory are left
-- out: the unit's derivations choose them. The library outputs' include
-- and lib directories come last, as in haskell.nix, so Cabal passes them
-- to ghc and records them in the registration that dependents link from.
configureArguments :: ConfigureArgumentCompatibility -> ElaboratedInstallPlan -> ElaboratedSharedConfig -> LibraryOutputs -> ElaboratedConfiguredPackage -> [ContextText]
configureArguments compatibility plan shared outputs unit =
  map (textWithoutContext . T.pack) (render flagsWithoutPaths)
    <> concat
      [ [ContextText (T.pack argument) (textContext path) | argument <- render flagsWithPath]
      | (path, flagsWithPath) <- [(pathWithStoreContext (T.pack path), flagsWithPath) | (path, flagsWithPath) <- planPaths] <> outputDirectories
      ]
    <> map (textWithoutContext . T.pack) (setupHsConfigureArgs unit)
  where
    render = commandShowOptions (configureCommand defaultProgramDb) . compatible
    compatible flags = case compatibility of
      UnderstoodByThisProgram -> flags
      UnderstoodByCabalVersion version -> filterConfigureFlags flags version
    planFlags = runIdentity $
      setupHsConfigureFlags
        (pure . makeSymbolicPath)
        plan
        []
        Nothing
        (ReadyPackage unit)
        shared
        (setupHsCommonFlags builderVerbosity Nothing (makeSymbolicPath "dist") [] False)
    (flagsWithoutPaths, planPaths) = separatePaths planFlags
      { configPackageDBs = []
      , configInstallDirs = mempty
      , configCommonFlags = (configCommonFlags planFlags)
          { setupDistPref = mempty
          , setupVerbosity = mempty
          }
      }
    (outputIncludeDirectories, outputLibDirectories) = libraryOutputDirectories outputs
    outputDirectories =
      [ (directory, mempty {configExtraIncludeDirs = [makeSymbolicPath (T.unpack (contextText directory))]})
      | directory <- outputIncludeDirectories
      ]
        <> [ (directory, mempty {configExtraLibDirs = [makeSymbolicPath (T.unpack (contextText directory))]})
           | directory <- outputLibDirectories
           ]

-- | The flags without their paths, and each path with flags that set only
-- that path, so that the argument that names it can get its context.
separatePaths :: ConfigFlags -> (ConfigFlags, [(FilePath, ConfigFlags)])
separatePaths flags =
  ( flags
      { configProgramPaths = []
      , configProgramPathExtra = mempty
      , configHcPath = NoFlag
      , configHcPkg = NoFlag
      , configScratchDir = NoFlag
      , configExtraLibDirs = []
      , configExtraLibDirsStatic = []
      , configExtraFrameworkDirs = []
      , configExtraIncludeDirs = []
      }
  , concat
      [ [(path, mempty {configProgramPaths = [(program, path)]}) | (program, path) <- configProgramPaths flags]
      , [(path, mempty {configProgramPathExtra = toNubList [path]}) | path <- fromNubList (configProgramPathExtra flags)]
      , [(path, mempty {configHcPath = Flag path}) | Flag path <- [configHcPath flags]]
      , [(path, mempty {configHcPkg = Flag path}) | Flag path <- [configHcPkg flags]]
      , [(path, mempty {configScratchDir = Flag path}) | Flag path <- [configScratchDir flags]]
      , [(getSymbolicPath path, mempty {configExtraLibDirs = [path]}) | path <- configExtraLibDirs flags]
      , [(getSymbolicPath path, mempty {configExtraLibDirsStatic = [path]}) | path <- configExtraLibDirsStatic flags]
      , [(getSymbolicPath path, mempty {configExtraFrameworkDirs = [path]}) | path <- configExtraFrameworkDirs flags]
      , [(getSymbolicPath path, mempty {configExtraIncludeDirs = [path]}) | path <- configExtraIncludeDirs flags]
      ]
  )

-- | The haddock flags without their paths, and each path with flags that
-- set only that path, so that the argument that names it can get its context.
separateHaddockPaths :: HaddockFlags -> (HaddockFlags, [(FilePath, HaddockFlags)])
separateHaddockPaths flags =
  ( flags
      { haddockProgramPaths = []
      , haddockCss = NoFlag
      , haddockHscolourCss = NoFlag
      , haddockResourcesDir = NoFlag
      }
  , concat
      [ [(path, mempty {haddockProgramPaths = [(program, path)]}) | (program, path) <- haddockProgramPaths flags]
      , [(path, mempty {haddockCss = Flag path}) | Flag path <- [haddockCss flags]]
      , [(path, mempty {haddockHscolourCss = Flag path}) | Flag path <- [haddockHscolourCss flags]]
      , [(path, mempty {haddockResourcesDir = Flag path}) | Flag path <- [haddockResourcesDir flags]]
      ]
  )

-- | The outputs of the C libraries that the unit's components get from
-- their @extra-libraries@ and from per-package rules.
libraryOutputsFor :: LibraryMap -> ElaboratedConfiguredPackage -> LibraryOutputs
libraryOutputsFor libraryMap unit =
  componentLibraryOutputs libraryMap
    (T.pack (prettyShow (packageName unit)))
    (map (T.pack . prettyShow) (componentNamesOf unit))
    (extraLibraryNamesOf unit)

-- | The @extra-libraries@ of the components that the unit builds.
extraLibraryNamesOf :: ElaboratedConfiguredPackage -> [Text]
extraLibraryNamesOf unit = List.nub $ concatMap extraLibs $ case elabPkgOrComp unit of
  ElabComponent component -> case compComponentName component of
    Just name | Just component' <- lookupComponent (packageComponents (elabPkgDescription unit)) name -> [componentBuildInfo component']
    _ -> []
  ElabPackage _ -> enabledBuildInfos (packageComponents (elabPkgDescription unit)) (elabEnabledSpec unit)

componentNamesOf :: ElaboratedConfiguredPackage -> [ComponentName]
componentNamesOf unit = case elabPkgOrComp unit of
  ElabComponent component -> maybe [] pure (compComponentName component)
  ElabPackage _ -> map componentName (enabledComponents (packageComponents (elabPkgDescription unit)) (elabEnabledSpec unit))

-- | The include and lib directories of the unit's library outputs.
libraryOutputDirectories :: LibraryOutputs -> ([ContextText], [ContextText])
libraryOutputDirectories outputs =
  ( [rendered output <> "/include" | output <- includeOutputs outputs]
  , [rendered output <> "/lib" | output <- libraryOutputs outputs]
  )

unitText :: UnitId -> Text
unitText = storeNameify . T.pack . prettyShow

-- | Whether a library's installed registration can have include
-- directories that 'plannedRegistrationEntry' doesn't write, counting
-- those that a configure script's @.buildinfo@ can add. A unit's hsc2hs,
-- CPP and C compiler see those of all its dependencies, direct or not, so
-- such a library's entry for its dependents comes from its configure
-- derivation.
getsIncludeDirectoriesWhenInstalled :: ElaboratedConfiguredPackage -> Bool
getsIncludeDirectoriesWhenInstalled unit =
  not (null (installIncludes (libraryBuildInfoOf unit)))
    || not (null (elabPkgConfigDependencies unit))
    || inLibraryBuildTypeOf unit == Just Configure

-- | A library's package database entry before it's built, from
-- 'libraryInstalledPackageInfo' with an empty ABI hash and its interfaces
-- in 'plannedInterfaceDirectory'. It has the plan's include directories, so
-- dependents that need only those don't wait for the install.
plannedRegistrationEntry :: ElaboratedSharedConfig -> LibraryOutputs -> ElaboratedConfiguredPackage -> Either String ContextText
plannedRegistrationEntry shared outputs unit = do
  library <- maybe (Left $ "not a library: " <> prettyShow (elabUnitId unit)) Right $
    libraryIn packageWithIncludeDirectories (libraryNameOf unit)
  let entry =
        plannedInstalledPackageInfo (plannedInterfaceDirectory (unitText (elabUnitId unit))) mempty $
          libraryInstalledPackageInfo
            (const [])
            packageWithIncludeDirectories
            (mkAbiHash "")
            (libraryNameOf unit)
            library
            compiler
            (pkgConfigPlatform shared)
            False
            (plannedLibraryComponent compiler unit)
            mempty
  pure $ ContextText (T.pack (showInstalledPackageInfo entry)) (foldMap (textContext . includeDirectoryText) (IPI.includeDirs entry))
  where
    compiler = pkgConfigCompiler shared
    extraIncludeDirectories =
      map (pathWithStoreContext . T.pack) (elabExtraIncludeDirs unit) <> fst (libraryOutputDirectories outputs)
    -- Relative include-dirs don't reach the installed registration.
    packageWithIncludeDirectories =
      addExtraIncludeLibDirsFromConfigFlags (elabPkgDescription unit)
        mempty {configExtraIncludeDirs = map (makeSymbolicPath . T.unpack . contextText) extraIncludeDirectories}
    extraIncludeDirectoriesByPath = Map.fromList [(T.unpack (contextText directory), directory) | directory <- extraIncludeDirectories]
    includeDirectoryText directory =
      Map.findWithDefault (pathWithStoreContext (T.pack directory)) directory extraIncludeDirectoriesByPath

-- | The library's 'ComponentLocalBuildInfo' from the plan, with the fields
-- that 'libraryInstalledPackageInfo' reads, as Backpack's
-- @mkLinkedComponentsLocalBuildInfo@ makes them when Cabal configures it.
plannedLibraryComponent :: Compiler -> ElaboratedConfiguredPackage -> ComponentLocalBuildInfo
plannedLibraryComponent compiler unit =
  LibComponentLocalBuildInfo
    { componentLocalName = CLibName (libraryNameOf unit)
    , componentComponentId = elabComponentId unit
    , componentUnitId = elabUnitId unit
    , componentIsIndefinite_ = any isRequirement (elabLinkedInstantiatedWith unit)
    , componentInstantiatedWith = Map.toList (elabLinkedInstantiatedWith unit)
    , componentPackageDeps =
        [ (newSimpleUnitId (confInstId dependency), computeCompatPackageId (confSrcId dependency) (dependencyLibraryName dependency))
        | (dependency, _) <- elabLibDependencies unit
        ]
    , componentIncludes = []
    , componentExeDeps = []
    , componentInternalDeps = []
    , componentCompatPackageKey = computeCompatPackageKey compiler compatPackageName (packageVersion unit) (elabUnitId unit)
    , componentCompatPackageName = compatPackageName
    , componentExposedModules =
        [ if abstractUnitId providingUnit == elabUnitId unit && originalName == name
            then IPI.ExposedModule name Nothing
            else IPI.ExposedModule name (Just providedModule)
        | (name, providedModule@(OpenModule providingUnit originalName)) <- Map.toList (modShapeProvides (elabModuleShape unit))
        ]
    , componentIsPublic = libraryNameOf unit == LMainLibName
    }
  where
    compatPackageName = MungedPackageName (packageName unit) (libraryNameOf unit)
    isRequirement = \case
      OpenModuleVar _ -> True
      OpenModule _ _ -> False
    dependencyLibraryName dependency = case confCompName dependency of
      Just (CLibName name) -> name
      _ -> LMainLibName

libraryBuildInfoOf :: ElaboratedConfiguredPackage -> BuildInfo
libraryBuildInfoOf = maybe mempty libBuildInfo . libraryOf

-- | The library that a library unit builds.
libraryOf :: ElaboratedConfiguredPackage -> Maybe Library
libraryOf unit = libraryIn (elabPkgDescription unit) (libraryNameOf unit)

libraryIn :: PackageDescription -> LibraryName -> Maybe Library
libraryIn description name = case lookupComponent (packageComponents description) (CLibName name) of
  Just (CLib _ library) -> Just library
  _ -> Nothing

libraryNameOf :: ElaboratedConfiguredPackage -> LibraryName
libraryNameOf unit = case elabPkgOrComp unit of
  ElabComponent component | Just (CLibName name) <- compComponentName component -> name
  _ -> LMainLibName
