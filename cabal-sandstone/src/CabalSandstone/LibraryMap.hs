-- | The library-name map: the names that units list in
-- @extra-libraries@, each with the outputs whose @include@ and @lib@
-- directories a unit with the name gets. A Nix expression writes it
-- (nix/library-map.nix), so the tool doesn't know the package set.
module CabalSandstone.LibraryMap
  ( LibraryMap
  , LibraryOutputs (..)
  , readLibraryMap
  , libraryOutputsOf
  ) where

import Data.Aeson (FromJSON (..), eitherDecodeFileStrict, withObject, (.:))
import Data.List qualified as List
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Text (Text)
import System.Nix.DerivedPath (SingleDerivedPath)

import CabalSandstone.Derivations (parseDerivingPath)

data LibraryOutputs = LibraryOutputs
  { includeOutputs :: [SingleDerivedPath]
  , libraryOutputs :: [SingleDerivedPath]
  }

newtype LibraryMap = LibraryMap (Map Text LibraryOutputs)

instance FromJSON LibraryOutputs where
  parseJSON = withObject "library outputs" $ \object ->
    LibraryOutputs <$> (derivingPaths =<< object .: "includeOutputs") <*> (derivingPaths =<< object .: "libraryOutputs")
    where
      derivingPaths = traverse (either fail pure . parseDerivingPath)

instance FromJSON LibraryMap where
  parseJSON = withObject "library-name map" $ \object -> LibraryMap <$> object .: "libraries"

readLibraryMap :: FilePath -> IO LibraryMap
readLibraryMap path =
  eitherDecodeFileStrict path >>= either (\problem -> fail $ "cannot read the library-name map " <> path <> ": " <> problem) pure

-- | The outputs of the given library names. A name that the map doesn't
-- have adds nothing, so the unit's configure reports the library missing
-- unless the toolchain or a system dependency has it.
libraryOutputsOf :: LibraryMap -> [Text] -> LibraryOutputs
libraryOutputsOf (LibraryMap libraries) names = LibraryOutputs
  { includeOutputs = List.nub (concatMap includeOutputs mappedOutputs)
  , libraryOutputs = List.nub (concatMap libraryOutputs mappedOutputs)
  }
  where
    mappedOutputs = [outputs | name <- names, Just outputs <- [Map.lookup name libraries]]
