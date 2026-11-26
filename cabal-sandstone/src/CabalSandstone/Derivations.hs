-- | The derivations that have cabal-sandstone itself as their builder.
module CabalSandstone.Derivations
  ( OutputKind (..)
  , BuilderKind (..)
  , allBuilderKinds
  , Builders
  , buildersFromEnvironment
  , buildersOfBuilder
  , builderDerivation
  , disallowSubstitutes
  , opaque
  , built
  , builtOutput
  , modulesOutput
  , rendered
  , parseDerivingPath
  , renderDerivingPath
  , argumentLines
  , fromArgumentLines
  ) where

import Data.Char (toUpper)
import Data.Dependent.Sum (DSum (..))
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Some (Some (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Traversable (for)
import Data.Vector qualified as V
import System.Environment (lookupEnv)
import System.Nix.ContentAddress
import System.Nix.Derivation
import System.Nix.DerivedPath
import System.Nix.Hash
import System.Nix.OutputName
import System.Nix.Placeholder
import System.Nix.StorePath

import Sandstone.RemoteStore (storeDir)
import Sandstone.WriteDerivation (bad, out, outputsFromList)

import CabalSandstone.Tools

data OutputKind
  = -- | The builder writes a file or directory to @$out@.
    ValueOutput
  | -- | The builder adds derivations to the store through the builder
    -- RPC and registers one of them as its @out@ output. It registers
    -- a file or directory for each of the other outputs.
    DerivationOutput [OutputName]

-- | The kinds of derivation that the tool writes, each run by its own
-- executable, so that a change to code it doesn't link keeps its store path.
data BuilderKind
  = CompilerDescriptionBuilder
  | PackageIndexBuilder
  | UnpackSourceBuilder
  | ProjectPlanBuilder
  | ProjectBuilder
  | PackageSkeletonBuilder
  | ConfigureUnitBuilder
  | PlannedRegistrationBuilder
  | UnitPlanBuilder
  | InstallUnitBuilder
  | PkgConfigModuleBuilder
  deriving (Eq, Ord, Show, Enum, Bounded)

allBuilderKinds :: [BuilderKind]
allBuilderKinds = [minBound .. maxBound]

-- | The name of the kind's executable after @cabal-sandstone-@.
builderKindName :: BuilderKind -> Text
builderKindName = \case
  CompilerDescriptionBuilder -> "compiler-description"
  PackageIndexBuilder -> "package-index"
  UnpackSourceBuilder -> "unpack-source"
  ProjectPlanBuilder -> "project-plan"
  ProjectBuilder -> "project"
  PackageSkeletonBuilder -> "package-skeleton"
  ConfigureUnitBuilder -> "configure-unit"
  PlannedRegistrationBuilder -> "planned-registration"
  UnitPlanBuilder -> "unit-plan"
  InstallUnitBuilder -> "install-unit"
  PkgConfigModuleBuilder -> "pkg-config-module"

-- | The kinds of derivation that a builder writes. A derivation names the
-- executables of these only, so it doesn't change when another kind's
-- executable does.
writtenBuilderKinds :: BuilderKind -> [BuilderKind]
writtenBuilderKinds = \case
  ProjectBuilder ->
    [ UnpackSourceBuilder
    , PackageSkeletonBuilder
    , ConfigureUnitBuilder
    , PlannedRegistrationBuilder
    , UnitPlanBuilder
    , InstallUnitBuilder
    , PkgConfigModuleBuilder
    ]
  UnitPlanBuilder -> [InstallUnitBuilder]
  PkgConfigModuleBuilder -> [PkgConfigModuleBuilder]
  _ -> []

-- | The variable that names a kind's executable in a builder's
-- environment, such as @installUnitBuilder@. The wrapper's variable is
-- 'wrapperVariable' of it.
builderVariable :: BuilderKind -> String
builderVariable kind = case T.splitOn "-" (builderKindName kind) of
  first : rest -> T.unpack first <> concatMap capitalized rest <> "Builder"
  [] -> "Builder"
  where
    capitalized word = case T.unpack word of
      initial : others -> toUpper initial : others
      [] -> []

-- | The store objects of the builders' executables, by kind.
newtype Builders = Builders (Map BuilderKind StorePath)

-- | Read the executables of the given kinds from the variables named by
-- the given function, as 'toolsFromEnvironment' reads the tools.
buildersFromEnvironment :: (String -> String) -> [BuilderKind] -> IO Builders
buildersFromEnvironment variableName kinds = fmap (Builders . Map.fromList) $ for kinds $ \kind -> do
  let variable = variableName (builderVariable kind)
  value <- lookupEnv variable
  case value of
    Nothing -> fail $ "the environment variable " <> variable <> " is not set"
    Just path -> (,) kind <$> either fail pure (parseStorePath (T.pack path))

-- | The executables that a builder's derivation names: those of the kinds
-- it writes.
buildersOfBuilder :: BuilderKind -> IO Builders
buildersOfBuilder = buildersFromEnvironment id . writtenBuilderKinds

builderStorePath :: Builders -> BuilderKind -> StorePath
builderStorePath (Builders paths) kind =
  Map.findWithDefault (error $ "no executable for the builder " <> T.unpack (builderKindName kind)) kind paths

opaque :: StorePath -> SingleDerivedPath
opaque = SingleDerivedPath_Opaque

-- | The @out@ output of what the given path names.
built :: SingleDerivedPath -> SingleDerivedPath
built derivation = SingleDerivedPath_Built derivation out

-- | The text that Nix replaces with the store path when it builds a
-- derivation that has the path as an input.
rendered :: SingleDerivedPath -> Text
rendered = pathOrPlaceholderFromSingleDerivedPath storeDir

-- | A deriving path as the Nix command line writes it, with @^@
-- between a derivation and its output.
parseDerivingPath :: Text -> Either String SingleDerivedPath
parseDerivingPath text =
  either (\invalid -> Left $ "not a deriving path: " <> T.unpack text <> ": " <> show invalid) Right $
    parseSingleDerivedPath storeDir (T.replace "^" "!" text)

renderDerivingPath :: SingleDerivedPath -> Text
renderDerivingPath = T.replace "!" "^" . singleDerivedPathToText storeDir

-- | A list of command line arguments or paths as the value of one
-- environment variable.
argumentLines :: [Text] -> Text
argumentLines = T.intercalate "\n"

fromArgumentLines :: Text -> [Text]
fromArgumentLines = filter (not . T.null) . T.lines

contentAddressed :: ContentAddressMethod -> ContentAddressedDerivationOutput
contentAddressed method = ContentAddressedDerivationOutput
  { caMethod = method
  , caHashAlgo = Some HashAlgo_SHA256
  }

-- | The output of a library unit's plan derivation next to @out@: the
-- unit's module map.
modulesOutput :: OutputName
modulesOutput = OutputName $ bad "modules"

builtOutput :: OutputName -> SingleDerivedPath -> SingleDerivedPath
builtOutput outputName derivation = SingleDerivedPath_Built derivation outputName

-- | Caches don't have the outputs of cabal-sandstone's derivations, and
-- Nix would ask every substituter about every content-addressed one.
disallowSubstitutes :: (Text, Text)
disallowSubstitutes = ("allowSubstitutes", "")

builderDerivation
  :: Builders
  -> Tools
  -> Text
  -- ^ The derivation's name. With a 'DerivationOutput' it must end in
  -- @.drv@.
  -> OutputKind
  -> BuilderKind
  -> [SingleDerivedPath]
  -- ^ The inputs, next to the builders and the tools.
  -> [(Text, Text)]
  -> Derivation
builderDerivation builders tools derivationName outputKind kind inputPaths environment = Derivation
  { name = bad derivationName
  , outputs = case outputKind of
      ValueOutput -> outputsFromList [out]
      DerivationOutput valueOutputs -> DerivationType_ContentAddressing :=> Map.fromList
        ( (out, contentAddressed ContentAddressMethod_Text)
            : [(valueOutput, contentAddressed ContentAddressMethod_NixArchive) | valueOutput <- valueOutputs]
        )
  , inputs = foldMap derivationInputsFromSingleDerivedPath $
      [opaque (builderStorePath builders builderKind) | builderKind <- kind : writtenBuilderKinds kind]
      <>
      [ opaque (bash tools)
      , opaque (coreutils tools)
      , opaque (lndir tools)
      , opaque (configureScriptTools tools)
      ] <> inputPaths
  , platform = "x86_64-linux"
  , builder = renderStorePath (builderStorePath builders kind) <> "/bin/cabal-sandstone-" <> builderKindName kind
  , args = V.empty
  , env = Map.fromList $
      [ ("name", derivationName)
      , ("system", "x86_64-linux")
      , ("PATH", renderStorePath (coreutils tools) <> "/bin")
      , ("LANG", "C.UTF-8")
      , disallowSubstitutes
      ]
      <> (case outputKind of
            ValueOutput -> [("out", renderPlaceholder $ createPlaceholder out)]
            DerivationOutput _ -> [("requiredSystemFeatures", "builder-rpc-v0")])
      <> [ (T.pack (builderVariable written), renderStorePath (builderStorePath builders written))
         | written <- writtenBuilderKinds kind
         ]
      <> toolEnvironment tools
      <> environment
  }
