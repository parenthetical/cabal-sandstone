-- | The pkg-config map: the pkg-config modules that units can depend
-- on, each with the deriving path of the output that has its @.pc@
-- file, and the @pkg-config@ program. A Nix expression writes it, so
-- the tool doesn't know the package set.
--
-- A @.pc@ file names the modules that it requires, not their store
-- paths. A resolver derivation per module builds the module's output,
-- reads its @.pc@ file and writes the resolvers of the required modules.
-- Its output is a derivation whose output lists the pkg-config
-- directories of the module and of everything that it requires.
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
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Vector qualified as V
import System.Directory (doesFileExist)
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
  { moduleOutput :: SingleDerivedPath
  , pcFileDirectory :: Maybe Text
  -- ^ The directory of the module's @.pc@ file in the output, when it
  -- isn't @lib/pkgconfig@ or @share/pkgconfig@.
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
    DerivingPathText output <- object .: "derivingPath"
    PkgConfigModule output <$> object .:? "subpath"

instance FromJSON PkgConfigMap where
  parseJSON = withObject "pkg-config map" $ \object -> do
    DerivingPathText program <- object .: "pkgConfig"
    PkgConfigMap program <$> object .: "modules"

readPkgConfigMap :: FilePath -> IO PkgConfigMap
readPkgConfigMap path =
  eitherDecodeFileStrict path >>= either (\problem -> fail $ "cannot read the pkg-config map " <> path <> ": " <> problem) pure

-- | The resolver of a module. It is the same derivation wherever it is
-- written, so units and the modules that require it share it.
pkgConfigResolver :: BuilderProgram -> Tools -> StorePath -> Text -> PkgConfigModule -> Derivation
pkgConfigResolver program tools mapFile moduleName module' =
  builderDerivation program tools (resolverName moduleName <> ".drv") (DerivationOutput []) ["builder", "pkg-config-module"]
    [opaque mapFile, moduleOutput module']
    [ ("pkgConfigMap", renderStorePath mapFile)
    , ("module", moduleName)
    , ("moduleOutput", rendered (moduleOutput module'))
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
  output <- getEnv "moduleOutput"
  statedDirectory <- getEnv "pcFileDirectory"
  tools <- toolsFromEnvironment id
  program <- builderProgramFromExecutable

  let pcFileName = T.unpack moduleName <> ".pc"
      candidateDirectories
        | null statedDirectory = [output </> "lib/pkgconfig", output </> "share/pkgconfig"]
        | otherwise = [output </> statedDirectory]
  directory <- filterM (\candidate -> doesFileExist (candidate </> pcFileName)) candidateDirectories >>= \case
    found : _ -> pure found
    [] -> fail $ "the output of the pkg-config module " <> T.unpack moduleName <> " doesn't have " <> pcFileName
      <> " in " <> List.intercalate " or " candidateDirectories
  required <- requiredModules <$> T.readFile (directory </> pcFileName)
  requiredResolvers <- forM required $ \requiredName -> case Map.lookup requiredName pkgConfigModules of
    Just requiredModule -> pure (pkgConfigResolver program tools mapFile requiredName requiredModule)
    Nothing -> fail $ "the pkg-config module " <> T.unpack moduleName <> " requires " <> T.unpack requiredName
      <> ", which the pkg-config map doesn't have"
  outputObject <- either fail pure (storeObjectOf (T.pack output))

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
          [opaque (bash tools), opaque (coreutils tools), opaque outputObject] <> requiredDirectoryLists
      , platform = "x86_64-linux"
      , builder = renderStorePath (bash tools) <> "/bin/bash"
      , args = V.fromList
          [ "-c"
          , "set -eu; { echo \"$directory\"; for list in $requiredDirectoryLists; do cat \"$list\"; done; } | sort -u > \"$out\""
          ]
      , env = Map.fromList
          [ ("out", renderPlaceholder (createPlaceholder out))
          , ("PATH", renderStorePath (coreutils tools) <> "/bin")
          , ("directory", T.pack directory)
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
