-- | The pkg-config map: the pkg-config modules that units can depend
-- on, each with the deriving paths of the outputs that a build with the
-- module gets, one of which has its @.pc@ file, and the @pkg-config@
-- program. A Nix expression writes it, so the tool doesn't know the
-- package set.
--
-- A @.pc@ file names the modules that it requires, not their store
-- paths. A resolver derivation per module builds the module's outputs,
-- reads its @.pc@ file and those of the required modules that the
-- outputs have, and writes the resolvers of the other required modules.
-- Its output is a derivation whose output lists the pkg-config
-- directories of the module's outputs and of everything that it
-- requires.
module CabalSandstone.PkgConfigMap
  ( PkgConfigMap (..)
  , PkgConfigModule (..)
  , readPkgConfigMap
  , pkgConfigResolver
  , resolvedPkgConfigDirectories
  , pkgConfigModuleBuilder
  , requiredModules
  ) where

import Control.Monad (filterM, forM)
import Data.Aeson (FromJSON (..), eitherDecodeFileStrict, withObject, withText, (.:), (.:?))
import Data.List qualified as List
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Vector qualified as V
import System.Directory (doesDirectoryExist, doesFileExist)
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.Nix.Derivation
import System.Nix.DerivedPath (SingleDerivedPath)
import System.Nix.Placeholder (createPlaceholder, renderPlaceholder)
import System.Nix.StorePath (StorePath)

import Sandstone.CompileModules (storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, out, outputsFromList)

import CabalSandstone.Derivations
import CabalSandstone.Tools

data PkgConfigModule = PkgConfigModule
  { moduleOutputs :: [SingleDerivedPath]
  , pcFileDirectory :: Maybe Text
  -- ^ The directory of the @.pc@ files in the outputs, when it isn't
  -- @lib/pkgconfig@ or @share/pkgconfig@.
  }

data PkgConfigMap = PkgConfigMap
  { pkgConfigProgram :: SingleDerivedPath
  , pkgConfigModules :: Map Text PkgConfigModule
  }

newtype DerivingPathText = DerivingPathText SingleDerivedPath

instance FromJSON DerivingPathText where
  parseJSON = withText "deriving path" $ either fail (pure . DerivingPathText) . parseDerivingPath

instance FromJSON PkgConfigModule where
  parseJSON = withObject "pkg-config module" $ \object -> do
    outputs <- object .: "derivingPaths"
    PkgConfigModule [output | DerivingPathText output <- outputs] <$> object .:? "subpath"

instance FromJSON PkgConfigMap where
  parseJSON = withObject "pkg-config map" $ \object -> do
    DerivingPathText program <- object .: "pkgConfig"
    PkgConfigMap program <$> object .: "modules"

readPkgConfigMap :: FilePath -> IO PkgConfigMap
readPkgConfigMap path =
  eitherDecodeFileStrict path >>= either (\problem -> fail $ "cannot read the pkg-config map " <> path <> ": " <> problem) pure

-- | The resolver of a module. It is the same derivation wherever it is
-- written, so units and the modules that require it share it.
pkgConfigResolver :: Builders -> Tools -> StorePath -> Text -> PkgConfigModule -> Derivation
pkgConfigResolver builders tools mapFile moduleName module' =
  builderDerivation builders tools (resolverName moduleName <> ".drv") (DerivationOutput []) PkgConfigModuleBuilder
    (opaque mapFile : moduleOutputs module')
    [ ("pkgConfigMap", renderStorePath mapFile)
    , ("module", moduleName)
    , ("moduleOutputs", T.unwords (map rendered (moduleOutputs module')))
    , ("pcFileDirectory", fromMaybe "" (pcFileDirectory module'))
    ]

resolverName :: Text -> Text
resolverName moduleName = "pkg-config-" <> storeNameify moduleName

-- | The file that lists the pkg-config directories that a resolver
-- collects.
resolvedPkgConfigDirectories :: StorePath -> SingleDerivedPath
resolvedPkgConfigDirectories resolver = built (built (opaque resolver))

pkgConfigModuleBuilder :: IO ()
pkgConfigModuleBuilder = do
  mapPath <- getEnv "pkgConfigMap"
  mapFile <- either fail pure (parseStorePath (T.pack mapPath))
  PkgConfigMap{pkgConfigModules} <- readPkgConfigMap mapPath
  moduleName <- T.pack <$> getEnv "module"
  outputs <- words <$> getEnv "moduleOutputs"
  statedDirectory <- getEnv "pcFileDirectory"
  tools <- toolsFromEnvironment id
  builders <- buildersOfBuilder PkgConfigModuleBuilder

  let candidateDirectories
        | null statedDirectory = concatMap (\output -> [output </> "lib/pkgconfig", output </> "share/pkgconfig"]) outputs
        | otherwise = map (</> statedDirectory) outputs
  directories <- filterM doesDirectoryExist candidateDirectories
  let pcFileOf name = do
        let pcFileName = T.unpack name <> ".pc"
        fmap (</> pcFileName) . listToMaybe
          <$> filterM (\directory -> doesFileExist (directory </> pcFileName)) directories
  pcFileOf moduleName >>= \case
    Nothing -> fail $ "the outputs of the pkg-config module " <> T.unpack moduleName <> " don't have "
      <> T.unpack moduleName <> ".pc in " <> List.intercalate " or " candidateDirectories
    Just _ -> pure ()
  -- A required module that the outputs have adds its own requirements;
  -- one that they don't have gets its map entry's resolver.
  let resolversOf _ [] = pure []
      resolversOf visited (name : pending)
        | name `Set.member` visited = resolversOf visited pending
        | otherwise = pcFileOf name >>= \case
            Just pcFile -> do
              required <- requiredModules <$> T.readFile pcFile
              resolversOf (Set.insert name visited) (pending <> required)
            Nothing -> case Map.lookup name pkgConfigModules of
              Just requiredModule ->
                (pkgConfigResolver builders tools mapFile name requiredModule :)
                  <$> resolversOf (Set.insert name visited) pending
              Nothing -> fail $ "the pkg-config module " <> T.unpack moduleName <> " requires " <> T.unpack name
                <> ", which neither its outputs nor the pkg-config map have"
  requiredResolvers <- resolversOf Set.empty [moduleName]
  outputObjects <- traverse (either fail pure . storeObjectOf . T.pack) outputs

  socketPath <- builderSocketPath
  result <- runBuilderRpc socketPath $ do
    resolvers <- forM requiredResolvers $ \resolver -> do
      Right inserted <- insertDerivation remoteStoreOps resolver
      pure inserted
    let requiredDirectoryLists = map resolvedPkgConfigDirectories resolvers
    Right collect <- insertDerivation remoteStoreOps $ Derivation
      { name = bad (resolverName moduleName)
      , outputs = outputsFromList [out]
      , inputs = foldMap derivationInputsFromSingleDerivedPath $
          [opaque (bash tools), opaque (coreutils tools)] <> map opaque outputObjects <> requiredDirectoryLists
      , platform = "x86_64-linux"
      , builder = renderStorePath (bash tools) <> "/bin/bash"
      , args = V.fromList
          [ "-c"
          , "set -eu; { for directory in $directories; do echo \"$directory\"; done; for list in $requiredDirectoryLists; do cat \"$list\"; done; } | sort -u > \"$out\""
          ]
      , env = Map.fromList
          [ ("out", renderPlaceholder (createPlaceholder out))
          , ("PATH", renderStorePath (coreutils tools) <> "/bin")
          , ("directories", T.unwords (map T.pack directories))
          , ("requiredDirectoryLists", T.unwords (map rendered requiredDirectoryLists))
          , disallowSubstitutes
          ]
      }
    registerOutput collect out
  either (fail . show) pure result

-- | The modules that a @.pc@ file's @Requires@ and @Requires.private@
-- fields name. @pkg-config --cflags@ reads both. A field lists names
-- separated by commas or spaces, each optionally followed by a version
-- constraint.
requiredModules :: Text -> [Text]
requiredModules pcFile = List.nub (concatMap namesOf requirementFields)
  where
    requirementFields =
      [ value
      | line <- T.lines pcFile
      , let (field, rest) = T.breakOn ":" line
      , T.strip field `elem` ["Requires", "Requires.private"]
      , Just value <- [T.stripPrefix ":" rest]
      ]
    namesOf = withoutVersions . concatMap splitOperators . T.words . T.map (\character -> if character == ',' then ' ' else character)
    isOperatorCharacter character = character `elem` ("<>=!" :: String)
    splitOperators = T.groupBy (\left right -> isOperatorCharacter left == isOperatorCharacter right)
    withoutVersions = \case
      operator : _version : rest | T.all isOperatorCharacter operator -> withoutVersions rest
      name : rest -> name : withoutVersions rest
      [] -> []
