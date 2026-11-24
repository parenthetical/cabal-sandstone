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
import Data.Functor.Identity (runIdentity)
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
import Distribution.Client.Types (GenericReadyPackage (ReadyPackage), PackageLocation (LocalUnpackedPackage))
import Distribution.Package (mkPackageName)
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Command (commandShowOptions)
import Distribution.Simple.PackageIndex (lookupPackageName)
import Distribution.Simple.Program.Db (defaultProgramDb)
import Distribution.Simple.Setup (CommonSetupFlags (..), ConfigFlags (..), configureCommand)
import Distribution.Types.UnitId (UnitId)
import Distribution.Utils.Path (makeSymbolicPath)
import Distribution.Version (Version)
import System.Environment (getEnv)
import System.FilePath (dropTrailingPathSeparator, makeRelative, normalise)
import System.Nix.Derivation
import System.Nix.StorePath

import Sandstone.CompileModules (shellQuote, storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, out, outputsFromList)
import System.Nix.Placeholder (createPlaceholder, renderPlaceholder)

import CabalSandstone.CompilerDescription (CompilerDescription (installedPackages), builderVerbosity, readCompilerDescription)
import CabalSandstone.Derivations
import CabalSandstone.ProjectPlan
import CabalSandstone.Tools
import CabalSandstone.UnitPlan (unitPlanEnvironment)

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
  tools <- toolsFromEnvironment id
  program <- builderProgramFromExecutable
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

      sourceOf unit = case elabPkgSourceLocation unit of
        LocalUnpackedPackage directory ->
          let relative = dropTrailingPathSeparator (normalise (makeRelative projectRoot directory))
          in case Map.lookup relative packageSources of
            Just source -> pure source
            Nothing -> fail $ "the project description does not have the source of the package in " <> relative
        _ -> fail $ "packages that are not in the project's directory are not supported yet: " <> prettyShow (elabUnitId unit)

      unitPlanDerivation :: UnitId -> StateT UnitPlanDerivations BuilderRpcM StorePath
      unitPlanDerivation unitId = do
        known <- gets (Map.lookup unitId)
        case (known, Map.lookup unitId configuredUnits) of
          (Just derivation, _) -> pure derivation
          (Nothing, Nothing) -> fail $ "not a configured unit of the plan: " <> prettyShow unitId
          (Nothing, Just unit) -> do
            dependencyDerivations <- traverse unitPlanDerivation (dependencyClosure unitId)
            source <- lift $ sourceOf unit
            let installedDependencies = map (built . built . opaque) dependencyDerivations
                unitName = storeNameify $ T.pack $ prettyShow unitId
            Right derivation <- lift $ insertDerivation remoteStoreOps $
              builderDerivation program tools (unitName <> ".drv") DerivationOutput ["builder", "unit-plan"]
                ([opaque ghc, opaque source] <> installedDependencies)
                (unitPlanEnvironment
                  (renderStorePath ghc)
                  source
                  (map T.pack $ configureArguments setupCabalVersion installPlan sharedConfig unit)
                  (map rendered installedDependencies)
                  (elabRequiresRegistration unit))
            liftIO $ T.putStrLn $ "unit " <> unitName <> ": " <> renderStorePath derivation
            modify $ Map.insert unitId derivation
            pure derivation

  socketPath <- builderSocketPath
  linksDerivationOrError <- runBuilderRpc socketPath $ do
    let projectUnits = [unitId | (unitId, unit) <- Map.toList configuredUnits, elabLocalToProject unit]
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
                <> [ "ln -s " <> rendered installed <> " $out/" <> shellQuote (storeNameify $ T.pack $ prettyShow unitId)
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
configureArguments setupCabalVersion plan shared unit =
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
    withoutPaths = planFlags
      { configPackageDBs = []
      , configInstallDirs = mempty
      , configCommonFlags = (configCommonFlags planFlags)
          { setupDistPref = mempty
          , setupVerbosity = mempty
          }
      }
