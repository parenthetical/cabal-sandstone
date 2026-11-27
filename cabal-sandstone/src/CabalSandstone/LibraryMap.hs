-- | The library-name map: the names that units list in
-- @extra-libraries@, each with the outputs whose @include@ and @lib@
-- directories a unit with the name gets, and haskell.nix's per-package
-- rules, which give a component of a package libraries and programs that
-- its cabal file doesn't name. A Nix expression writes it
-- (nix/library-map.nix), so the tool doesn't know the package set.
module CabalSandstone.LibraryMap
  ( LibraryMap
  , LibraryOutputs (..)
  , readLibraryMap
  , componentLibraryOutputs
  ) where

import Data.Aeson (FromJSON (..), Value (Object), eitherDecodeFileStrict, withObject, (.!=), (.:), (.:?))
import Data.List qualified as List
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Text (Text)
import System.Nix.DerivedPath (SingleDerivedPath)

import CabalSandstone.Derivations (parseDerivingPath)

data LibraryOutputs = LibraryOutputs
  { includeOutputs :: [SingleDerivedPath]
  , libraryOutputs :: [SingleDerivedPath]
  , programOutputs :: [SingleDerivedPath]
  -- ^ From the @build-tools@ of haskell.nix's rules: the outputs whose
  -- @bin@ directories the unit gets on @PATH@, as for its own build tools.
  }

instance Semigroup LibraryOutputs where
  first <> second = LibraryOutputs
    { includeOutputs = List.nub (includeOutputs first <> includeOutputs second)
    , libraryOutputs = List.nub (libraryOutputs first <> libraryOutputs second)
    , programOutputs = List.nub (programOutputs first <> programOutputs second)
    }

instance Monoid LibraryOutputs where
  mempty = LibraryOutputs [] [] []

data ComponentRule = ComponentRule
  { ruleOutputs :: LibraryOutputs
  , replacesExtraLibraries :: Bool
  -- ^ From haskell.nix's mkForce: the component gets the rule's outputs
  -- instead of those of its @extra-libraries@.
  }

data LibraryMap = LibraryMap
  { librariesByName :: Map Text LibraryOutputs
  , rulesByPackage :: Map Text (Map Text ComponentRule)
  -- ^ By package name, then by component name as Cabal prints it, such as
  -- @lib@ or @exe:NAME@.
  }

instance FromJSON LibraryOutputs where
  parseJSON = withObject "library outputs" $ \object ->
    LibraryOutputs
      <$> (derivingPaths =<< object .: "includeOutputs")
      <*> (derivingPaths =<< object .: "libraryOutputs")
      <*> (derivingPaths =<< object .:? "programOutputs" .!= [])
    where
      derivingPaths = traverse (either fail pure . parseDerivingPath)

instance FromJSON ComponentRule where
  parseJSON = withObject "component rule" $ \object ->
    ComponentRule <$> parseJSON (Object object) <*> object .: "replacesExtraLibraries"

instance FromJSON LibraryMap where
  parseJSON = withObject "library-name map" $ \object ->
    LibraryMap <$> object .: "libraries" <*> object .: "packages"

readLibraryMap :: FilePath -> IO LibraryMap
readLibraryMap path =
  eitherDecodeFileStrict path >>= either (\problem -> fail $ "cannot read the library-name map " <> path <> ": " <> problem) pure

-- | The outputs that a unit's components get: those of their rules, and
-- those of its @extra-libraries@ names unless a rule replaces them. A
-- name that the map doesn't have adds nothing, so the unit's configure
-- reports the library missing unless the toolchain or a system dependency
-- has it.
componentLibraryOutputs
  :: LibraryMap
  -> Text
  -> [Text]
  -- ^ The names of the components that the unit builds.
  -> [Text]
  -- ^ The names in their @extra-libraries@.
  -> LibraryOutputs
componentLibraryOutputs LibraryMap{librariesByName, rulesByPackage} packageName componentNames libraryNames =
  namedOutputs <> foldMap ruleOutputs rules
  where
    rules =
      [ rule
      | Just componentRules <- [Map.lookup packageName rulesByPackage]
      , componentName <- componentNames
      , Just rule <- [Map.lookup componentName componentRules]
      ]
    namedOutputs
      | any replacesExtraLibraries rules = mempty
      | otherwise = mconcat [outputs | name <- libraryNames, Just outputs <- [Map.lookup name librariesByName]]
