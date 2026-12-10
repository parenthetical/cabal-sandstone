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
  , unitText
  , replConfiguredLink
  , replCallLink
  , replExtraSourceObjectsLink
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
import Distribution.Package (PackageName, mkPackageName, packageId, packageName, packageVersion)
import Distribution.PackageDescription
  ( BuildInfo (extraLibs, installIncludes)
  , BuildType (Configure, Simple)
  , Library (libBuildInfo)
  , PackageDescription (..)
  , lookupComponent
  )
import Distribution.Types.PackageHeader qualified as PackageHeader
import Distribution.Types.Component (Component (CLib), componentBuildInfo, componentName, partitionComponents)
import Distribution.Backpack.ConfiguredComponent (ConfiguredComponent)
import Distribution.Backpack.LinkedComponent (LinkedComponent (lc_shape), lc_insts)
import Distribution.Client.ProjectPlanning.SetupPolicy (packageSetupScriptStyle)
import Distribution.Client.SetupWrapper (componentSetupBuildType)
import Distribution.Solver.Types.ComponentDeps qualified as ComponentDeps
import Distribution.Solver.Types.ComponentPlan (ComponentPlanNode (PlanInstantiation, PlanWholePackage), PlanNodeKey, PlannedPackage (plannedPackageSetupCabalVersion))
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
import CabalSandstone.ExtraSources (ExtraSourcesInputs (..), extraSourcesEnvironment)
import CabalSandstone.SourceFiles (LocalPackageSource (..), PackageSourceInput (..), copySourceFiles, readPackageSources)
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
  , ReplCallInputs (..)
  , UnitPlanInputs (..)
  , configureUnitEnvironment
  , replCallEnvironment
  , unitPlanEnvironment
  )

-- | The source in the store of each package of the project, by where the
-- plan has it, as the value of an environment variable. That is the
-- package's directory relative to the project root, or for a plan that
-- cabal made outside a derivation, the package's directory or the sdist
-- tarball of a source-repository-package.
data UnitDerivation
  = -- | A unit plan derivation, whose output is the unit's install
    -- derivation, and for a library its package database entry from
    -- before it's built. A local unit also has what a repl reads.
    UnitPlanDerivation StorePath (Maybe SingleDerivedPath) (Maybe ReplOutputs)
  | InstallDerivation StorePath

-- | What a repl of a unit reads instead of its installed files. The
-- result links each in a directory named after the unit.
data ReplOutputs = ReplOutputs
  { replConfigured :: SingleDerivedPath
  , replCall :: SingleDerivedPath
  , replExtraSourceObjects :: SingleDerivedPath
  }

-- | The names of the links to 'ReplOutputs' in a repl unit's directory of
-- the result.
replConfiguredLink, replCallLink, replExtraSourceObjectsLink :: FilePath
replConfiguredLink = "configured"
replCallLink = "repl-call"
replExtraSourceObjectsLink = "extra-source-objects"

installedUnit :: UnitDerivation -> SingleDerivedPath
installedUnit = \case
  UnitPlanDerivation plan _ _ -> built (built (opaque plan))
  InstallDerivation install -> built (opaque install)

unitDerivationPath :: UnitDerivation -> StorePath
unitDerivationPath = \case
  UnitPlanDerivation plan _ _ -> plan
  InstallDerivation install -> install

type UnitDerivations = Map PlanNodeKey UnitDerivation

-- | Simple or Configure for a component that cabal-install configures
-- in-process, so that its modules can be built separately. 'Nothing' for a
-- unit built whole. Backpack's units with signatures and their
-- instantiations are built whole, since compile derivations don't
-- typecheck signatures or write their interfaces.
perModuleBuildType :: BuildSpec -> Maybe BuildType
perModuleBuildType spec = case buildSpecNode spec of
  PlanWholePackage _ -> Nothing
  PlanInstantiation _ -> Nothing
  _
    | hasHoles -> Nothing
    | otherwise -> mfilter (`elem` [Simple, Configure]) (inLibraryBuildTypeOf spec)
  where
    hasHoles = maybe False (not . null . lc_insts . snd) (buildSpecLinking spec)

isBuiltWhole :: BuildSpec -> Bool
isBuiltWhole = isNothing . perModuleBuildType

projectBuilder :: IO ()
projectBuilder = do
  ProjectPlan{componentPlan, installPlan, sharedConfig} <- readProjectPlan =<< getEnv "plan"
  BuildPlan{buildPlanSpecs, buildPlanKeysByUnitId} <- either fail pure $ makeBuildPlan componentPlan installPlan
  description <- readCompilerDescription =<< getEnv "compilerDescription"
  -- Empty for a plan that cabal made outside a derivation. Its local
  -- packages are in directories outside the store.
  projectRoot <- getEnv "projectDescription"
  packageSources <- readPackageSources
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

      -- A unit's source, with the store objects or derivation output
      -- that it is in as context, and its skeleton.
      sourceOf unit = case elabPkgSourceLocation unit of
        LocalUnpackedPackage directory
          | Just (LocalPackageFiles files) <- Map.lookup (packageSourceKey directory) packageSources -> do
              let packageDirectory = scratchDirectory </> "source-" <> prettyShow (elabUnitId unit)
              liftIO $ copySourceFiles files packageDirectory
              (skeleton, packageFileList) <- writeSkeleton unit (T.pack packageDirectory)
              pure (SourceFiles files, skeleton, packageFileList)
          | null projectRoot || projectRoot `List.isPrefixOf` directory ->
              fail $ "the project does not have the source of the package in " <> packageSourceKey directory
          -- A package of a locked source-repository-package.
          | otherwise -> do
              let packageDirectory = T.pack (dropTrailingPathSeparator (normalise directory))
              packageDirectoryText <- either fail pure (pathInStoreText packageDirectory)
              (skeleton, packageFileList) <- writeSkeleton unit packageDirectory
              pure (SourceDirectory packageDirectoryText, skeleton, packageFileList)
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
          | Just (LocalPackageTarball tarball) <- Map.lookup (packageSourceKey tarballPath) packageSources ->
              unpackTarball unit (opaque tarball)
        RemoteTarballPackage _ (Just tarballPath)
          | Just (LocalPackageTarball tarball) <- Map.lookup (packageSourceKey tarballPath) packageSources ->
              unpackTarball unit (opaque tarball)
        RemoteSourceRepoPackage _ (Just tarballPath)
          | Just (LocalPackageTarball tarball) <- Map.lookup (packageSourceKey tarballPath) packageSources ->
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
            (ValueOutputs [packageFilesOutput]) PackageSkeletonBuilder [("source", rendered unpacked)]
        pure
          ( SourceDirectory (rendered unpacked)
          , built (opaque skeletonDerivation)
          , builtOutput packageFilesOutput (opaque skeletonDerivation)
          )

      packageSourceKey directory
        | null projectRoot = dropTrailingPathSeparator (normalise directory)
        | otherwise = dropTrailingPathSeparator (normalise (makeRelative projectRoot directory))

      -- Only for packages whose source is an input of this derivation.
      -- Content-addressed, so a module edit leaves its store path unchanged.
      writeSkeleton unit packageDirectory = do
        let name = prettyShow (packageId unit)
            skeletonDirectory = scratchDirectory </> "skeleton-" <> prettyShow (elabUnitId unit)
            packageFileListPath = scratchDirectory </> "package-files-" <> prettyShow (elabUnitId unit)
        liftIO $ copySkeleton (T.unpack packageDirectory) skeletonDirectory packageFileListPath
        Right skeleton <- insertFileFromPath remoteStoreOps skeletonDirectory (storeNameify (T.pack name) <> "-skeleton")
        Right packageFileList <- insertFileFromPath remoteStoreOps packageFileListPath (storeNameify (T.pack name) <> "-package-files")
        pure (opaque skeleton, opaque packageFileList)

      -- What @cabal build all@ builds: the libraries and executables of
      -- the packages in the project's directory, and their test suites
      -- and benchmarks when the project turns those on. The plan also
      -- has the test suites that are not turned on.
      isProjectTarget spec =
        elabLocalToProject unit
          && isInProjectDirectory unit
          && case buildSpecComponentName spec of
            Just (CTestName _) -> optStanzaLookup TestStanzas (elabStanzasRequested unit) == Just True
            Just (CBenchName _) -> optStanzaLookup BenchStanzas (elabStanzasRequested unit) == Just True
            _ -> True
        where
          unit = buildSpecUnit spec
      isInProjectDirectory unit = case elabPkgSourceLocation unit of
        LocalUnpackedPackage directory -> projectRoot `List.isPrefixOf` directory
        _ -> False

      -- The files that list the pkg-config directories of a unit's
      -- pkg-config modules, and pkg-config itself when it has any.
      pkgConfigInputsOf spec = case map (T.pack . prettyShow) (pkgConfigModulesOf spec) of
        [] -> pure ([], [])
        moduleNames -> case pkgConfigMap of
          Nothing -> fail $ prettyShow (buildSpecUnitId spec) <> " depends on pkg-config modules, and there is no pkg-config map"
          Just (mapFile, PkgConfigMap{pkgConfigProgram, pkgConfigModules}) -> do
            directoryLists <- for moduleNames $ \moduleName -> case Map.lookup moduleName pkgConfigModules of
              Nothing -> fail $ "the pkg-config map doesn't have " <> T.unpack moduleName <> ", which " <> prettyShow (buildSpecUnitId spec) <> " depends on"
              Just module' -> do
                Right resolver <- insertDerivation remoteStoreOps (pkgConfigResolver builders tools mapFile pkgConfigProgram moduleName module')
                pure (resolvedPkgConfigDirectories resolver)
            pure ([pkgConfigProgram], directoryLists)

      libraryOutputsOfUnit spec =
        foldMap (\libraryMap -> libraryOutputsFor libraryMap (packageName (buildSpecPackageHeader spec)) (buildSpecComponents spec)) maybeLibraryMap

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
                  , buildsLibrary dependencySpec
                  ]
            dependencyDerivations <- traverse (unitDerivation . nodeKeyOf) libraryDependencies
            -- The unit's plan derivation runs these tools too, so it has
            -- to wait for them.
            buildToolDerivations <- traverse unitDerivation
              (filter (`Map.member` configuredNodes) (buildSpecExeDependencies spec))
            -- The packages of a custom Setup.hs's setup-depends, and what
            -- they depend on, are installed before it is compiled.
            let setupDependencies = buildSpecSetupDependencies spec
                setupPackageIds = map (unitText . setupDependencyUnitId) setupDependencies
                setupUnits = List.nub
                  [ needed
                  | direct <- filter (`Map.member` configuredNodes) (map setupDependencyKey setupDependencies)
                  , needed <- direct : dependencyClosure direct
                  , Just neededSpec <- [Map.lookup needed configuredNodes]
                  , buildsLibrary neededSpec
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
            (source, skeleton, packageFileList) <- lift $ sourceOf unit
            (pkgConfigTools, pkgConfigDirectoryLists) <- lift $ pkgConfigInputsOf spec
            let unitLibraryOutputs = libraryOutputsOfUnit spec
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
                  , isBuiltWhole awaitedSpec
                  , needed <- awaited : map unitIdOf (dependencyClosure awaitedKey)
                  ]
                dependenciesWithPlannedOutputs =
                  [ ( dependency
                    , derivation
                    , case derivation of
                        UnitPlanDerivation plan (Just registration) _
                          | dependency `notElem` librariesToWaitFor -> Just (plan, registration)
                        _ -> Nothing
                    )
                  | (dependency, derivation) <- zip libraryDependencies dependencyDerivations
                  ]
                isLibrary = buildsLibrary spec
                -- A repl can only target a project's own packages.
                writesReplCall = elabLocalToProject unit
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
            derivation <- case perModuleBuildType spec of
                Nothing -> do
                  Right install <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools unitName ValueOutput InstallUnitBuilder
                      ( installEnvironment InstallInputs
                          { installGhc = ghcText
                          , installSource = source
                          , installConfiguration = ConfigureWith $
                              configureArgumentsFor unitName ghcText
                                (planArguments $ case inLibraryBuildTypeOf spec of
                                  Just _ -> UnderstoodByThisProgram
                                  Nothing -> UnderstoodByCabalVersion (setupCabalVersionOf compilerCabalVersion spec))
                                (rendered (built (opaque installedDatabase)))
                          , installCompiledModules = Nothing
                          , installCompiledSources = Nothing
                          , installInLibraryBuildType = inLibraryBuildTypeOf spec
                          , installSetupDependencies = SetupDependencies
                              { setupPackageIds
                              , setupPackageDatabase = setupDatabase
                              }
                          , installBuildTools = map rendered buildTools
                          , installPkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , installSystemDependencies = searchPathDependencies
                          , installIsRegistered = isLibrary
                          , installName = unitName
                          , installHaddockArguments = haddockArguments $ case inLibraryBuildTypeOf spec of
                              Just _ -> UnderstoodByThisProgram
                              Nothing -> UnderstoodByCabalVersion (setupCabalVersionOf compilerCabalVersion spec)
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
                          , configurePackageFileList = rendered packageFileList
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
                      else if getsIncludeDirectoriesWhenInstalled spec
                        then pure (Just (builtOutput registrationOutput (opaque configureDerivation)))
                        else do
                          entry <- either fail pure (plannedRegistrationEntry sharedConfig unitLibraryOutputs spec)
                          Right registration <- lift $ insertDerivation remoteStoreOps $
                            builderDerivation builders tools (unitName <> "-registration") ValueOutput PlannedRegistrationBuilder
                              [ ("unitName", textWithoutContext unitName)
                              , ("passAsFile", textWithoutContext "entry")
                              , ("entry", entry)
                              ]
                          pure (Just (built (opaque registration)))
                  let configured = built (opaque configureDerivation)
                  Right extraSourcesDerivation <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools (unitName <> "-extra-sources.drv") (DerivationOutput []) ExtraSourcesPlanBuilder
                      ( extraSourcesEnvironment ExtraSourcesInputs
                          { extraSourcesGhc = ghcText
                          , extraSourcesSkeleton = rendered skeleton
                          , extraSourcesConfigured = rendered configured
                          , extraSourcesInstalledPackageDatabase = built (opaque installedDatabase)
                          , extraSourcesBuildTools = map rendered buildTools
                          , extraSourcesPkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , extraSourcesSystemDependencies = map renderStorePath systemDependencies
                          , extraSourcesLibraryOutputs = map rendered libraryOutputInputs
                          }
                      )
                  let extraSourceObjects = built (built (opaque extraSourcesDerivation))
                  Right plan <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools (unitName <> ".drv")
                      (DerivationOutput (if isLibrary then [modulesOutput] else []))
                      UnitPlanBuilder
                      ( unitPlanEnvironment UnitPlanInputs
                          { unitGhc = ghcText
                          , unitSource = source
                          , unitSkeleton = rendered skeleton
                          , unitConfigured = rendered configured
                          , unitConfiguration = rendered (builtOutput configurationOutput (opaque configureDerivation))
                          , unitPlannedDependencies =
                              [ PlannedDependency (unitText dependency) (rendered (planOutput modulesOutput plan))
                              | (dependency, _, Just (plan, _)) <- dependenciesWithPlannedOutputs
                              ]
                          , unitPlannedPackageDatabase = rendered (built (opaque plannedDatabase))
                          , unitInstalledPackageDatabase = built (opaque installedDatabase)
                          , unitExtraSourceObjectsDerivation = built (opaque extraSourcesDerivation)
                          , unitBuildTools = map rendered buildTools
                          , unitPkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , unitSystemDependencies = map renderStorePath systemDependencies
                          , unitLibraryOutputs = map rendered libraryOutputInputs
                          , unitIsLibrary = isLibrary
                          , unitBuildType = buildType
                          , unitHaddockArguments = haddockArguments UnderstoodByThisProgram
                          }
                      )
                  replOutputs <-
                    if not writesReplCall
                      then pure Nothing
                      else do
                        Right replCallDerivation <- lift $ insertDerivation remoteStoreOps $
                          builderDerivation builders tools (unitName <> "-repl-call") ValueOutput ReplCallBuilder
                            ( replCallEnvironment ReplCallInputs
                                { replCallSkeleton = rendered skeleton
                                , replCallConfigured = rendered configured
                                , replCallConfiguration = rendered (builtOutput configurationOutput (opaque configureDerivation))
                                , replCallPackageDatabase = rendered (built (opaque plannedDatabase))
                                , replCallBuildTools = map rendered buildTools
                                , replCallPkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                                , replCallSystemDependencies = searchPathDependencies
                                , replCallBuildType = buildType
                                }
                            )
                        pure $ Just ReplOutputs
                          { replConfigured = configured
                          , replCall = built (opaque replCallDerivation)
                          , replExtraSourceObjects = extraSourceObjects
                          }
                  pure (UnitPlanDerivation plan plannedRegistration replOutputs)
            liftIO $ T.putStrLn $ "unit " <> unitName <> ": " <> contextText (renderStorePath (unitDerivationPath derivation))
            modify $ Map.insert nodeKey derivation
            pure derivation

  connection <- builderStoreConnection
  linksDerivationOrError <- runBuilderRpc connection $ do
    projectUnits <- if null requestedUnits
      then pure [nodeKey | (nodeKey, spec) <- Map.toList configuredNodes, isProjectTarget spec]
      else for requestedUnits $ \unitId ->
        maybe (fail ("not a source unit of the plan: " <> prettyShow unitId)) pure (Map.lookup unitId buildPlanKeysByUnitId)
    unitDerivations <- flip evalStateT Map.empty $
      traverse (\nodeKey -> (,) nodeKey <$> unitDerivation nodeKey) projectUnits

    -- A repl unit's directory has what its GHCi call reads, and the repl
    -- doesn't wait for the unit's compiles or link.
    let unitLinkCommands nodeKey derivation = case derivation of
          UnitPlanDerivation _ _ (Just ReplOutputs{replConfigured, replCall, replExtraSourceObjects})
            | Just spec <- Map.lookup nodeKey configuredNodes
            , not (null (elabReplTarget (buildSpecUnit spec))) ->
                ("mkdir " <> unitLink)
                  : [ "ln -s " <> rendered output <> textWithoutContext (" " <> unitLinkText <> "/" <> shellQuote (T.pack link))
                    | (link, output) <- [(replConfiguredLink, replConfigured), (replCallLink, replCall), (replExtraSourceObjectsLink, replExtraSourceObjects)]
                    ]
          _ -> ["ln -s " <> rendered (installedUnit derivation) <> " " <> unitLink]
          where
            unitLinkText = "$out/" <> shellQuote (unitText (unitIdOf nodeKey))
            unitLink = textWithoutContext unitLinkText
    Right linksDerivation <- insertDerivation remoteStoreOps $ ContextDerivation
      { contextDerivationName = bad linksName
      , contextDerivationOutputs = outputsFromList [out]
      , contextDerivationPlatform = "x86_64-linux"
      , contextDerivationBuilder = renderStorePath (bash tools) <> "/bin/bash"
      , contextDerivationArgs = V.fromList
          [ "-c"
          , bashBuilderScript $
              ["set -eu", "mkdir -p $out"]
                <> concat [unitLinkCommands nodeKey derivation | (nodeKey, derivation) <- unitDerivations]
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
inLibraryBuildTypeOf :: BuildSpec -> Maybe BuildType
inLibraryBuildTypeOf spec = case packageSetupScriptStyle (buildSpecPackageHeader spec) of
  SetupCustomExplicitDeps -> Nothing
  SetupCustomImplicitDeps -> Nothing
  SetupNonCustomExternalLib -> Just setupBuildType
  SetupNonCustomInternalLib -> Just setupBuildType
  where
    -- A package built whole counts as its main library or an executable,
    -- as in elaboration.
    setupBuildType = componentSetupBuildType buildsMainLibOrExe (PackageHeader.buildType (buildSpecPackageHeader spec))
    buildsMainLibOrExe = case buildSpecNode spec of
      PlanWholePackage _ -> True
      _ -> maybe False (componentIsMainLibOrExe . ComponentDeps.componentNameToComponent) (buildSpecComponentName spec)

-- | A Setup.hs with setup-depends is compiled against the Cabal library
-- that the plan chose for it, the others against the compiler's. Only a
-- package built whole has a Setup.hs of its own.
setupCabalVersionOf :: Version -> BuildSpec -> Version
setupCabalVersionOf compilerCabalVersion spec = case (packageSetupScriptStyle (buildSpecPackageHeader spec), buildSpecNode spec) of
  (SetupCustomExplicitDeps, PlanWholePackage planned) -> plannedPackageSetupCabalVersion planned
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

-- | The outputs of the C libraries that a unit's components get from
-- their @extra-libraries@ and from per-package rules.
libraryOutputsFor :: LibraryMap -> PackageName -> [Component] -> LibraryOutputs
libraryOutputsFor libraryMap package components =
  componentLibraryOutputs libraryMap
    (T.pack (prettyShow package))
    (map (T.pack . prettyShow . componentName) components)
    (List.nub (concatMap (extraLibs . componentBuildInfo) components))

-- | The package description with only the components that a node builds.
builtPackageDescription :: BuildSpec -> PackageDescription
builtPackageDescription spec =
  PackageDescription
    { packageHeader = buildSpecPackageHeader spec
    , packageComponents = partitionComponents (buildSpecComponents spec)
    }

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
getsIncludeDirectoriesWhenInstalled :: BuildSpec -> Bool
getsIncludeDirectoriesWhenInstalled spec =
  not (null (installIncludes (libraryBuildInfoOf spec)))
    || not (null (pkgConfigModulesOf spec))
    || inLibraryBuildTypeOf spec == Just Configure

-- | A library's package database entry before it's built, from
-- 'libraryInstalledPackageInfo' with an empty ABI hash and its interfaces
-- in 'plannedInterfaceDirectory'. It has the plan's include directories, so
-- dependents that need only those don't wait for the install.
plannedRegistrationEntry :: ElaboratedSharedConfig -> LibraryOutputs -> BuildSpec -> Either String ContextText
plannedRegistrationEntry shared outputs spec = do
  library <- maybe (Left $ "not a library: " <> prettyShow (elabUnitId unit)) Right $
    libraryIn packageWithIncludeDirectories (libraryNameOf spec)
  linking <- maybe (Left $ "not a component: " <> prettyShow (elabUnitId unit)) Right (buildSpecLinking spec)
  let entry =
        plannedInstalledPackageInfo (plannedInterfaceDirectory (unitText (elabUnitId unit))) mempty $
          libraryInstalledPackageInfo
            (const [])
            packageWithIncludeDirectories
            (mkAbiHash "")
            (libraryNameOf spec)
            library
            compiler
            (pkgConfigPlatform shared)
            False
            (plannedLibraryComponent compiler spec linking)
            mempty
  pure $ ContextText (T.pack (showInstalledPackageInfo entry)) (foldMap (textContext . includeDirectoryText) (IPI.includeDirs entry))
  where
    unit = buildSpecUnit spec
    compiler = pkgConfigCompiler shared
    extraIncludeDirectories =
      map (pathWithStoreContext . T.pack) (elabExtraIncludeDirs unit) <> fst (libraryOutputDirectories outputs)
    -- Relative include-dirs don't reach the installed registration.
    packageWithIncludeDirectories =
      addExtraIncludeLibDirsFromConfigFlags (builtPackageDescription spec)
        mempty {configExtraIncludeDirs = map (makeSymbolicPath . T.unpack . contextText) extraIncludeDirectories}
    extraIncludeDirectoriesByPath = Map.fromList [(T.unpack (contextText directory), directory) | directory <- extraIncludeDirectories]
    includeDirectoryText directory =
      Map.findWithDefault (pathWithStoreContext (T.pack directory)) directory extraIncludeDirectoriesByPath

-- | The library's 'ComponentLocalBuildInfo' from the plan, with the fields
-- that 'libraryInstalledPackageInfo' reads, as Backpack's
-- @mkLinkedComponentsLocalBuildInfo@ makes them when Cabal configures it.
plannedLibraryComponent :: Compiler -> BuildSpec -> (ConfiguredComponent, LinkedComponent) -> ComponentLocalBuildInfo
plannedLibraryComponent compiler spec (configured, linked) =
  LibComponentLocalBuildInfo
    { componentLocalName = CLibName (libraryNameOf spec)
    , componentComponentId = elabComponentId unit
    , componentUnitId = elabUnitId unit
    , componentIsIndefinite_ = any (isRequirement . snd) (lc_insts linked)
    , componentInstantiatedWith = lc_insts linked
    , componentPackageDeps =
        [ (newSimpleUnitId (confInstId dependency), computeCompatPackageId (confSrcId dependency) (dependencyLibraryName dependency))
        | dependency <- configuredComponentLibDependencies configured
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
        | (name, providedModule@(OpenModule providingUnit originalName)) <- Map.toList (modShapeProvides (lc_shape linked))
        ]
    , componentIsPublic = libraryNameOf spec == LMainLibName
    }
  where
    unit = buildSpecUnit spec
    compatPackageName = MungedPackageName (packageName unit) (libraryNameOf spec)
    isRequirement = \case
      OpenModuleVar _ -> True
      OpenModule _ _ -> False
    dependencyLibraryName dependency = case confCompName dependency of
      Just (CLibName name) -> name
      _ -> LMainLibName

libraryBuildInfoOf :: BuildSpec -> BuildInfo
libraryBuildInfoOf = maybe mempty libBuildInfo . libraryOf

-- | The library that a library node builds.
libraryOf :: BuildSpec -> Maybe Library
libraryOf spec = libraryIn (builtPackageDescription spec) (libraryNameOf spec)

libraryIn :: PackageDescription -> LibraryName -> Maybe Library
libraryIn description name = case lookupComponent (packageComponents description) (CLibName name) of
  Just (CLib _ library) -> Just library
  _ -> Nothing

libraryNameOf :: BuildSpec -> LibraryName
libraryNameOf spec = case buildSpecComponentName spec of
  Just (CLibName name) -> name
  _ -> LMainLibName
