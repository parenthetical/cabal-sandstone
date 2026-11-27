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
import Distribution.Client.InstallPlan qualified as InstallPlan
import Distribution.Client.ProjectPlanning
import Distribution.Client.ProjectPlanning.Types
import Distribution.Client.Setup (filterConfigureFlags)
import Distribution.Client.Types (GenericReadyPackage (ReadyPackage), PackageLocation (..))
import Distribution.Package (mkPackageName, packageId, packageName, packageVersion)
import Distribution.PackageDescription
  ( BuildInfo (extraLibs, includeDirs, installIncludes, otherModules)
  , BuildType (Configure, Simple)
  , Library (exposedModules, libBuildInfo)
  , enabledBuildInfos
  , enabledComponents
  , lookupComponent
  )
import Distribution.Types.Component (Component (CLib), componentBuildInfo, componentName)
import Distribution.Solver.Types.OptionalStanza (OptionalStanza (..), optStanzaLookup)
import Distribution.Types.ComponentName (ComponentName (..))
import Distribution.Types.LibraryName (LibraryName (..))
import Distribution.Types.MungedPackageName (MungedPackageName (..))
import Distribution.Client.Types.ConfiguredId (ConfiguredId (confInstId))
import Distribution.Pretty (prettyShow, showTokenStr)
import Distribution.Simple.Command (commandShowOptions)
import Distribution.Simple.PackageIndex (lookupPackageName)
import Distribution.Simple.Program.Db (defaultProgramDb)
import Distribution.Simple.Setup (CommonSetupFlags (..), ConfigFlags (..), configureCommand)
import Distribution.Backpack (OpenModule (..), abstractUnitId)
import Distribution.Backpack.ModuleShape (ModuleShape (modShapeProvides))
import Distribution.Types.UnitId (UnitId, mkUnitId, newSimpleUnitId)
import Distribution.Utils.Path (getSymbolicPath, makeSymbolicPath)
import Distribution.Version (Version)
import System.Environment (getEnv, lookupEnv)
import System.FilePath (dropTrailingPathSeparator, isAbsolute, makeRelative, normalise, (</>))
import System.Nix.Derivation
import System.Nix.DerivedPath (SingleDerivedPath)
import System.Nix.StorePath

import Sandstone.CompileModules (shellQuote, storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, out, outputsFromList)
import System.Nix.Placeholder (createPlaceholder, renderPlaceholder)

import CabalSandstone.CompilerDescription (CompilerDescription (installedPackages), builderVerbosity, readCompilerDescription)
import CabalSandstone.Derivations
import CabalSandstone.LibraryMap
import CabalSandstone.PackageIndex (hackageTarballUrl)
import CabalSandstone.PackageSource
import CabalSandstone.PackageSkeleton (copySkeleton)
import CabalSandstone.PkgConfigMap
import CabalSandstone.ProjectPlan
import CabalSandstone.Tools
import CabalSandstone.InstallUnit
import CabalSandstone.UnitPlan
  ( ConfigureUnitInputs (..)
  , DependencyAvailability (..)
  , DependencyDatabase (..)
  , DependencyUnit (..)
  , UnitPlanInputs (..)
  , configureUnitEnvironment
  , unitPlanEnvironment
  )

-- | The source in the store of each package of the project, by where the
-- plan has it, as the value of an environment variable. That is the
-- package's directory relative to the project root, or for a plan that
-- cabal made outside a derivation, the package's directory or the sdist
-- tarball of a source-repository-package.
packageSourceLines :: [(FilePath, StorePath)] -> Text
packageSourceLines sources =
  argumentLines [T.pack directory <> "\t" <> renderStorePath source | (directory, source) <- sources]

parsePackageSources :: Text -> Either String (Map FilePath StorePath)
parsePackageSources text = Map.fromList <$> traverse parseLine (fromArgumentLines text)
  where
    parseLine line = case T.splitOn "\t" line of
      [directory, source] -> (,) (T.unpack directory) <$> parseStorePath source
      _ -> Left $ "not a package source: " <> T.unpack line

data UnitDerivation
  = -- | A unit plan derivation, whose output is the unit's install
    -- derivation, and for a library the derivation of its planned
    -- package database entry.
    UnitPlanDerivation StorePath (Maybe StorePath)
  | InstallDerivation StorePath

installedUnit :: UnitDerivation -> SingleDerivedPath
installedUnit = \case
  UnitPlanDerivation plan _ -> built (built (opaque plan))
  InstallDerivation install -> built (opaque install)

unitDerivationPath :: UnitDerivation -> StorePath
unitDerivationPath = \case
  UnitPlanDerivation plan _ -> plan
  InstallDerivation install -> install

type UnitDerivations = Map UnitId UnitDerivation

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
  ProjectPlan{installPlan, sharedConfig} <- readProjectPlan =<< getEnv "plan"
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
  let configuredUnits = Map.fromList
        [ (elabUnitId unit, unit)
        | planUnit <- InstallPlan.toList installPlan
        , unit <- case planUnit of
            InstallPlan.Configured unit -> [unit]
            InstallPlan.Installed unit -> [unit]
            InstallPlan.PreExisting _ -> []
        ]

      -- Every configured unit that the given unit needs installed,
      -- directly or not. The lazy map keeps each unit's closure, built
      -- from those of its dependencies; a plain recursion takes time in
      -- the number of paths through the plan.
      dependencyClosures :: Map UnitId [UnitId]
      dependencyClosures = Map.map closureOf configuredUnits
        where
          closureOf unit = List.nub $ concatMap withDependencies $
            filter (`Map.member` configuredUnits) (elabOrderLibDependencies unit <> elabOrderExeDependencies unit)
          withDependencies dependency = dependency : dependencyClosure dependency
      dependencyClosure :: UnitId -> [UnitId]
      dependencyClosure unitId = Map.findWithDefault [] unitId dependencyClosures

      -- A unit's source directory, and the store object or derivation
      -- output that it is in.
      sourceOf unit = case elabPkgSourceLocation unit of
        LocalUnpackedPackage directory
          | Just source <- Map.lookup (packageSourceKey directory) packageSources -> do
              skeleton <- writeSkeleton unit (renderStorePath source)
              pure (opaque source, renderStorePath source, skeleton)
          | null projectRoot || projectRoot `List.isPrefixOf` directory ->
              fail $ "the project does not have the source of the package in " <> packageSourceKey directory
          -- A package of a locked source-repository-package.
          | otherwise -> do
              repository <- either fail pure (storeObjectOf (T.pack directory))
              let packageDirectory = T.pack (dropTrailingPathSeparator (normalise directory))
              skeleton <- writeSkeleton unit packageDirectory
              pure (opaque repository, packageDirectory, skeleton)
        RepoTarballPackage _ tarballPackageId _ -> do
          sha256 <- case elabPkgSourceHash unit of
            Just hash -> pure (T.pack (showHashValue hash))
            Nothing -> fail $ "the plan does not have the hash of the source of " <> prettyShow tarballPackageId
          (tarball, _) <- either fail pure $
            tarballDerivation (T.pack (prettyShow tarballPackageId) <> ".tar.gz") (T.pack (hackageTarballUrl tarballPackageId)) sha256
          Right fetchTarballDerivation <- insertDerivation remoteStoreOps tarball
          unpackTarball unit (built (opaque fetchTarballDerivation))
        -- cabal fetches a source-repository-package and writes its sdist
        -- tarball, which the build backend adds to the store.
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
            ([tarball] <> maybe [] (pure . opaque) cabalFile)
            (unpackSourceEnvironment (rendered tarball) (renderStorePath <$> cabalFile))
        let unpacked = built (opaque unpackDerivation)
        -- The unpacked source isn't an input of this derivation, so a
        -- derivation of its own writes the skeleton.
        Right skeletonDerivation <- insertDerivation remoteStoreOps $
          builderDerivation builders tools (T.pack name <> "-skeleton")
            ValueOutput PackageSkeletonBuilder [unpacked] [("source", rendered unpacked)]
        pure (unpacked, rendered unpacked, built (opaque skeletonDerivation))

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

      unitDerivation :: UnitId -> StateT UnitDerivations BuilderRpcM UnitDerivation
      unitDerivation unitId = do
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
            dependencyDerivations <- traverse unitDerivation libraryDependencies
            -- The unit's plan derivation runs these tools too, so it has
            -- to wait for them.
            buildToolDerivations <- traverse unitDerivation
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
            setupDerivations <- traverse unitDerivation setupUnits
            (source, sourceDirectory, skeleton) <- lift $ sourceOf unit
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
                -- so it has no module map, or when its installed
                -- registration can have include directories. Also wait for
                -- its own dependencies, since the unit can't tell which of
                -- their interfaces an installed library's interfaces name.
                librariesToWaitFor = List.nub
                  [ needed
                  | awaited <- libraryDependencies
                  , Just awaitedUnit <- [Map.lookup awaited configuredUnits]
                  , isBuiltWhole awaitedUnit || getsIncludeDirectoriesWhenInstalled awaitedUnit
                  , needed <- awaited : dependencyClosure awaited
                  ]
                dependencies =
                  [ DependencyUnit
                      { dependencyName = unitText dependency
                      , dependencyInstalledUnit = installedUnit derivation
                      , dependencyAvailability = case derivation of
                          UnitPlanDerivation plan (Just registration)
                            | dependency `notElem` librariesToWaitFor ->
                                PlannedModules
                                  (rendered (built (opaque registration)))
                                  (rendered (planOutput modulesOutput plan))
                          _ -> InstalledUnit (rendered (installedUnit derivation))
                      }
                  | (dependency, derivation) <- zip libraryDependencies dependencyDerivations
                  ]
                isLibrary = elabRequiresRegistration unit
                buildTools = map installedUnit buildToolDerivations <> pkgConfigTools <> programOutputs unitLibraryOutputs
                installedSetupPackages = map installedUnit setupDerivations
                planArguments compatibility = map T.pack $
                  configureArguments compatibility installPlan sharedConfig (withLibraryDirectories unitLibraryOutputs unit)
            derivation <- case perModuleBuildType unit of
                Nothing -> do
                  let installedDependencies = map installedUnit dependencyDerivations
                  Right install <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools unitName ValueOutput InstallUnitBuilder
                      ( [opaque ghc, source]
                          <> map opaque systemDependencies
                          <> installedDependencies
                          <> buildTools
                          <> pkgConfigDirectoryLists
                          <> libraryOutputInputs
                          <> installedSetupPackages
                      )
                      ( installEnvironment InstallInputs
                          { installGhc = ghcText
                          , installSource = sourceDirectory
                          , installConfigureArguments =
                              configureArgumentsFor unitName ghcText
                                (planArguments $ case inLibraryBuildTypeOf unit of
                                  Just _ -> UnderstoodByThisProgram
                                  Nothing -> UnderstoodByCabalVersion (setupCabalVersionOf compilerCabalVersion unit))
                                [rendered installed <> "/package.conf.d" | installed <- installedDependencies]
                          , installCompiledModules = Nothing
                          , installCompiledSources = Nothing
                          , installInLibraryBuildType = inLibraryBuildTypeOf unit
                          , installSetupDependencies = SetupDependencies
                              { setupPackageIds = map unitText setupUnitIds
                              , setupInstalledPackages = map rendered installedSetupPackages
                              }
                          , installBuildTools = map rendered buildTools
                          , installPkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , installSystemDependencies = searchPathDependencies
                          , installIsRegistered = isLibrary
                          , installName = unitName
                          }
                      )
                  pure (InstallDerivation install)
                Just buildType -> do
                  -- Written from the plan, so dependents configure
                  -- without waiting for this unit's plan. Its inputs
                  -- don't change with the sources, so an edit finds it
                  -- built. It takes the library map's include outputs that
                  -- the entry names, so they're among the entry's references
                  -- and reach dependents' sandboxes.
                  plannedRegistration <-
                    if isLibrary
                      then do
                        Right registration <- lift $ insertDerivation remoteStoreOps $
                          builderDerivation builders tools (unitName <> "-registration") ValueOutput PlannedRegistrationBuilder
                            ([opaque ghc] <> includeOutputs unitLibraryOutputs)
                            [ ("ghc", ghcText)
                            , ("unitName", unitName)
                            , ("entry", plannedRegistrationEntry unitLibraryOutputs unit)
                            ]
                        pure (Just registration)
                      else pure Nothing
                  let dependencyDatabases =
                        [ ( unitText dependency
                          , case dependencyDerivation of
                              UnitPlanDerivation _ (Just registration)
                                | dependency `notElem` librariesToWaitFor ->
                                    (built (opaque registration), PlannedRegistration (rendered (built (opaque registration))))
                              _ -> (installedUnit dependencyDerivation, InstalledDatabase (rendered (installedUnit dependencyDerivation)))
                          )
                        | (dependency, dependencyDerivation) <- zip libraryDependencies dependencyDerivations
                        ]
                  Right configureDerivation <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools (unitName <> "-configured") ValueOutput ConfigureUnitBuilder
                      ( [opaque ghc, skeleton]
                          <> map opaque systemDependencies
                          <> map (fst . snd) dependencyDatabases
                          <> buildTools
                          <> pkgConfigDirectoryLists
                          <> libraryOutputInputs
                      )
                      ( configureUnitEnvironment ConfigureUnitInputs
                          { configureGhc = ghcText
                          , configureSkeleton = rendered skeleton
                          , configureInstallName = unitName
                          , configurePlanArguments = planArguments UnderstoodByThisProgram
                          , configureDependencyDatabases = [(name, database) | (name, (_, database)) <- dependencyDatabases]
                          , configureBuildTools = map rendered buildTools
                          , configurePkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , configureSystemDependencies = searchPathDependencies
                          , configureBuildType = buildType
                          }
                      )
                  let configured = built (opaque configureDerivation)
                  Right plan <- lift $ insertDerivation remoteStoreOps $
                    builderDerivation builders tools (unitName <> ".drv")
                      (DerivationOutput (if isLibrary then [modulesOutput] else []))
                      UnitPlanBuilder
                      ( [opaque ghc, source, skeleton, configured]
                          <> map opaque systemDependencies
                          <> concat
                            [ case dependencyDerivation of
                                UnitPlanDerivation dependencyPlan (Just registration)
                                  | dependency `notElem` librariesToWaitFor ->
                                      [built (opaque registration), planOutput modulesOutput dependencyPlan]
                                _ -> [installedUnit dependencyDerivation]
                            | (dependency, dependencyDerivation) <- zip libraryDependencies dependencyDerivations
                            ]
                          <> buildTools
                          <> pkgConfigDirectoryLists
                          <> libraryOutputInputs
                      )
                      ( unitPlanEnvironment UnitPlanInputs
                          { unitGhc = ghcText
                          , unitSource = sourceDirectory
                          , unitSkeleton = rendered skeleton
                          , unitConfigured = rendered configured
                          , unitConfigureArguments = planArguments UnderstoodByThisProgram
                          , unitDependencies = dependencies
                          , unitBuildTools = map rendered buildTools
                          , unitPkgConfigDirectoryLists = map rendered pkgConfigDirectoryLists
                          , unitSystemDependencies = map renderStorePath systemDependencies
                          , unitLibraryOutputs = map rendered libraryOutputInputs
                          , unitIsLibrary = isLibrary
                          , unitBuildType = buildType
                          }
                      )
                  pure (UnitPlanDerivation plan plannedRegistration)
            liftIO $ T.putStrLn $ "unit " <> unitName <> ": " <> renderStorePath (unitDerivationPath derivation)
            modify $ Map.insert unitId derivation
            pure derivation

  connection <- builderStoreConnection
  linksDerivationOrError <- runBuilderRpc connection $ do
    let projectUnits
          | null requestedUnits = [unitId | (unitId, unit) <- Map.toList configuredUnits, isProjectTarget unit]
          | otherwise = requestedUnits
    unitDerivations <- flip evalStateT Map.empty $
      traverse (\unitId -> (,) unitId <$> unitDerivation unitId) projectUnits

    let installedUnits = [(unitId, installedUnit derivation) | (unitId, derivation) <- unitDerivations]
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
          , disallowSubstitutes
          ]
      }
    registerOutput linksDerivation out
    pure linksDerivation

  linksDerivation <- either (fail . show) pure linksDerivationOrError
  T.putStrLn $ "project: " <> renderStorePath linksDerivation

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
-- plan. The package databases, the install directories and the build
-- directory are left out: the unit's derivations choose them.
configureArguments :: ConfigureArgumentCompatibility -> ElaboratedInstallPlan -> ElaboratedSharedConfig -> ElaboratedConfiguredPackage -> [String]
configureArguments compatibility plan shared unit =
  commandShowOptions (configureCommand defaultProgramDb) compatibleFlags
    <> setupHsConfigureArgs unit
  where
    compatibleFlags = case compatibility of
      UnderstoodByThisProgram -> withoutPaths
      UnderstoodByCabalVersion version -> filterConfigureFlags withoutPaths version
    planFlags = runIdentity $
      setupHsConfigureFlags
        (pure . makeSymbolicPath)
        plan
        (ReadyPackage unit)
        shared
        (setupHsCommonFlags builderVerbosity Nothing (makeSymbolicPath "dist") [] False)
    withoutPaths = planFlags
      { configPackageDBs = []
      , configInstallDirs = mempty
      , configCommonFlags = (configCommonFlags planFlags)
          { setupDistPref = mempty
          , setupVerbosity = mempty
          }
      }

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
    Just name | Just component' <- lookupComponent (elabPkgDescription unit) name -> [componentBuildInfo component']
    _ -> []
  ElabPackage _ -> enabledBuildInfos (elabPkgDescription unit) (elabEnabledSpec unit)

componentNamesOf :: ElaboratedConfiguredPackage -> [ComponentName]
componentNamesOf unit = case elabPkgOrComp unit of
  ElabComponent component -> maybe [] pure (compComponentName component)
  ElabPackage _ -> map componentName (enabledComponents (elabPkgDescription unit) (elabEnabledSpec unit))

-- | Like haskell.nix's builder, so Cabal passes the directories to the
-- compiler and records them in the library's registration, from which
-- dependents link.
withLibraryDirectories :: LibraryOutputs -> ElaboratedConfiguredPackage -> ElaboratedConfiguredPackage
withLibraryDirectories outputs unit = unit
  { elabExtraIncludeDirs = elabExtraIncludeDirs unit <> [T.unpack (rendered output) <> "/include" | output <- includeOutputs outputs]
  , elabExtraLibDirs = elabExtraLibDirs unit <> [T.unpack (rendered output) <> "/lib" | output <- libraryOutputs outputs]
  }

-- | The modules that a library provides from other modules, under the
-- same name or another one, as ghc-pkg writes them.
reexportedModules :: ElaboratedConfiguredPackage -> [Text]
reexportedModules unit =
  [ T.pack (prettyShow name) <> " from " <> T.pack (prettyShow providingUnitId) <> ":" <> T.pack (prettyShow originalName)
  | (name, OpenModule providingUnit originalName) <- Map.toList (modShapeProvides (elabModuleShape unit))
  , let providingUnitId = abstractUnitId providingUnit
  , providingUnitId /= elabUnitId unit || originalName /= name
  ]

unitText :: UnitId -> Text
unitText = storeNameify . T.pack . prettyShow

-- | Whether a library's installed registration can have include
-- directories that 'plannedRegistrationEntry' doesn't write, counting
-- those that a configure script's @.buildinfo@ can add. A unit's hsc2hs,
-- CPP and C compiler see those of all its dependencies, direct or not.
getsIncludeDirectoriesWhenInstalled :: ElaboratedConfiguredPackage -> Bool
getsIncludeDirectoriesWhenInstalled unit =
  not (null (installIncludes (libraryBuildInfoOf unit)))
    || not (null (elabPkgConfigDependencies unit))
    || inLibraryBuildTypeOf unit == Just Configure

-- | A library's package database entry before it is built. Its
-- interfaces are next to the database, in @interfaces@, where a compile
-- derivation links the ones it reads. It has the include directories
-- that the plan knows, so that dependents of a library with only those
-- don't wait for its install.
plannedRegistrationEntry :: LibraryOutputs -> ElaboratedConfiguredPackage -> Text
plannedRegistrationEntry outputs unit = registrationFields unit <> T.unlines
  ( [ "exposed: True"
    , "exposed-modules: " <> T.intercalate ", " (map (T.pack . prettyShow) exposed <> reexportedModules unit)
    , "hidden-modules: " <> T.unwords (map (T.pack . prettyShow) hidden)
    , "import-dirs: ${pkgroot}/interfaces"
    ]
      <> [ "include-dirs: " <> T.unwords (map (T.pack . showTokenStr) includeDirectories)
         | not (null includeDirectories)
         ]
  )
  where
    (exposed, hidden) = case libraryOf unit of
      Just library -> (exposedModules library, otherModules (libBuildInfo library))
      Nothing -> ([], [])
    -- Relative include-dirs don't reach the installed registration.
    includeDirectories =
      filter isAbsolute (map getSymbolicPath (includeDirs (libraryBuildInfoOf unit)))
        <> elabExtraIncludeDirs (withLibraryDirectories outputs unit)

libraryBuildInfoOf :: ElaboratedConfiguredPackage -> BuildInfo
libraryBuildInfoOf = maybe mempty libBuildInfo . libraryOf

-- | The library that a library unit builds.
libraryOf :: ElaboratedConfiguredPackage -> Maybe Library
libraryOf unit = case lookupComponent (elabPkgDescription unit) (CLibName (libraryNameOf unit)) of
  Just (CLib library) -> Just library
  _ -> Nothing

-- | The fields of a library unit's package database entry that the
-- plan states, apart from its modules.
registrationFields :: ElaboratedConfiguredPackage -> Text
registrationFields unit = T.unlines $
  [ "name: " <> T.pack (prettyShow (MungedPackageName (packageName unit) (libraryNameOf unit)))
  , "version: " <> T.pack (prettyShow (packageVersion unit))
  , "visibility: public"
  , "id: " <> T.pack (prettyShow (elabUnitId unit))
  , "key: " <> T.pack (prettyShow (elabUnitId unit))
  , "depends: " <> T.unwords [T.pack (prettyShow (confInstId dependency)) | (dependency, _) <- elabLibDependencies unit]
  ]
    <> case libraryNameOf unit of
      LMainLibName -> []
      LSubLibName name ->
        [ "package-name: " <> T.pack (prettyShow (packageName unit))
        , "lib-name: " <> T.pack (prettyShow name)
        ]

libraryNameOf :: ElaboratedConfiguredPackage -> LibraryName
libraryNameOf unit = case elabPkgOrComp unit of
  ElabComponent component | Just (CLibName name) <- compComponentName component -> name
  _ -> LMainLibName
