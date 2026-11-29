-- | The modules of a library unit and the compile derivation of each,
-- as the @modules@ output of the unit's plan derivation. A unit that
-- depends on the library reads it to give each of its modules the
-- interfaces of only the library modules that the module needs.
module CabalSandstone.ModuleMap
  ( InterfaceSource (..)
  , ModuleMap
  , ModuleEntry (..)
  , renderModuleMap
  , parseModuleMap
  , neededInterfaces
  , dependencyDirectory
  , interfaceDirectoryOf
  , dependencyPackageDatabase
  , plannedInterfaceDirectory
  ) where

import Data.Map (Map)
import Data.Map qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.Nix.StorePath (StorePath, storePathToText)

import Sandstone.RemoteStore (storeDir)

import CabalSandstone.Tools (parseStorePath)

-- | The compile derivation of a module of some unit.
data InterfaceSource = InterfaceSource
  { unitName :: Text
  , modulePath :: Text
  -- ^ The module's name with @/@ between its parts.
  , compileDerivation :: StorePath
  } deriving (Eq, Ord, Show)

data ModuleEntry = ModuleEntry
  { moduleDerivation :: StorePath
  , readWithModule :: Set InterfaceSource
  -- ^ The other interfaces that @ghc@ can read when it reads this
  -- module's interface: those of the modules it imports, directly or
  -- not, in its own unit and in others.
  } deriving (Eq, Show)

-- | The entries of one unit, by module path.
type ModuleMap = Map Text ModuleEntry

-- | Where a unit's plan derivation and its compile derivations put a
-- dependency's package database and interfaces, relative to the
-- package directory.
dependencyDirectory :: Text -> Text
dependencyDirectory unit = "sandstone-dependencies/" <> unit

interfaceDirectoryOf :: Text -> Text
interfaceDirectoryOf unit = dependencyDirectory unit <> "/interfaces"

-- | Where the configure derivation, the unit plan and the compile
-- derivations put the package database of a unit's dependencies. Its
-- entries' @${pkgroot}@ is @sandstone-dependencies@.
dependencyPackageDatabase :: Text
dependencyPackageDatabase = "sandstone-dependencies/package.conf.d"

-- | The interface directory in a planned library's package database
-- entry, which resolves to 'interfaceDirectoryOf' the library in
-- 'dependencyPackageDatabase'.
plannedInterfaceDirectory :: Text -> FilePath
plannedInterfaceDirectory unit = "${pkgroot}/" <> T.unpack unit <> "/interfaces"

renderModuleMap :: ModuleMap -> Text
renderModuleMap entries = T.unlines
  [ T.intercalate "\t" $
      [path, storePathToText storeDir (moduleDerivation entry)]
        <> [ T.intercalate "|" [unitName source, modulePath source, storePathToText storeDir (compileDerivation source)]
           | source <- Set.toList (readWithModule entry)
           ]
  | (path, entry) <- Map.toList entries
  ]

parseModuleMap :: Text -> Either String ModuleMap
parseModuleMap text = Map.fromList <$> traverse parseLine (filter (not . T.null) (T.lines text))
  where
    parseLine line = case T.splitOn "\t" line of
      path : derivation : sources -> do
        parsedDerivation <- parseStorePath derivation
        parsedSources <- traverse parseSource sources
        pure (path, ModuleEntry parsedDerivation (Set.fromList parsedSources))
      _ -> Left $ "not a module map line: " <> T.unpack line
    parseSource source = case T.splitOn "|" source of
      [unit, path, derivation] -> InterfaceSource unit path <$> parseStorePath derivation
      _ -> Left $ "not an interface source: " <> T.unpack source

-- | The interfaces that compiling a module can read because it imports
-- the given module of a dependency.
neededInterfaces :: Map Text ModuleMap -> Text -> Text -> Either String (Set InterfaceSource)
neededInterfaces dependencyMaps unit path =
  case Map.lookup unit dependencyMaps >>= Map.lookup path of
    Nothing -> Left $ "the module map of " <> T.unpack unit <> " does not have the module " <> T.unpack path
    Just entry -> Right $ Set.insert (InterfaceSource unit path (moduleDerivation entry)) (readWithModule entry)
