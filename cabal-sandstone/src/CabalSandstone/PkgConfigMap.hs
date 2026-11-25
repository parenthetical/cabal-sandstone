-- | The pkg-config map: the pkg-config modules that units can depend
-- on, each with the deriving path of the output that has its @.pc@
-- file, and the @pkg-config@ program. A Nix expression writes it, so
-- the tool doesn't know the package set.
module CabalSandstone.PkgConfigMap
  ( PkgConfigMap (..)
  , PkgConfigModule (..)
  , readPkgConfigMap
  ) where

import Data.Aeson (FromJSON (..), eitherDecodeFileStrict, withObject, withText, (.:), (.:?))
import Data.Map (Map)
import Data.Text (Text)
import System.Nix.DerivedPath (SingleDerivedPath)

import CabalSandstone.Derivations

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
