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
  , configurationOutput
  , registrationOutput
  , headersOutput
  , packageFilesOutput
  , rendered
  , parseDerivingPath
  , renderDerivingPath
  , derivingPathText
  , argumentLines
  , fromArgumentLines
  , contextLinesEnvironment
  , contextLinesFromEnvironment
  , runBuilder
  ) where

import Data.Char (toUpper)
import Data.Dependent.Sum (DSum (..))
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Set qualified as Set
import Data.Some (Some (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Traversable (for)
import Data.Vector qualified as V
import System.Environment (getEnv, lookupEnv)
import System.IO (BufferMode (LineBuffering), hSetBuffering, stdout)
import System.Nix.ContentAddress
import System.Nix.Derivation
import System.Nix.DerivedPath
import System.Nix.Hash
import System.Nix.OutputName
import System.Nix.Placeholder
import System.Nix.StorePath
import Sandstone.StringContext

import Sandstone.RemoteStore (storeDir)
import Sandstone.WriteDerivation (bad, intercalateContext, out, outputsFromList)

import CabalSandstone.Tools

data OutputKind
  = -- | The builder writes a file or directory to @$out@.
    ValueOutput
  | -- | The builder writes a file or directory to @$out@ and to each of
    -- the other outputs.
    ValueOutputs [OutputName]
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
  | PackageDatabaseBuilder
  | UnitPlanBuilder
  | ExtraSourcesPlanBuilder
  | ReplCallBuilder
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
  PackageDatabaseBuilder -> "package-database"
  UnitPlanBuilder -> "unit-plan"
  ExtraSourcesPlanBuilder -> "extra-sources-plan"
  ReplCallBuilder -> "repl-call"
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
    , PackageDatabaseBuilder
    , UnitPlanBuilder
    , ExtraSourcesPlanBuilder
    , ReplCallBuilder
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

-- | The path, or the placeholder that Nix replaces with an output's
-- path, with the path as context.
rendered :: SingleDerivedPath -> ContextText
rendered = derivedPathText storeDir

-- | A deriving path as the Nix command line writes it, with @^@
-- between a derivation and its output.
parseDerivingPath :: Text -> Either String SingleDerivedPath
parseDerivingPath text =
  either (\invalid -> Left $ "not a deriving path: " <> T.unpack text <> ": " <> show invalid) Right $
    parseSingleDerivedPath storeDir text

renderDerivingPath :: SingleDerivedPath -> Text
renderDerivingPath = singleDerivedPathToTextWithCaret storeDir

-- | A deriving path as text, with its derivation's file as context, as
-- Nix's @unsafeDiscardOutputDependency@ gives it: a builder that writes
-- derivations with the path needs the file, not the outputs.
derivingPathText :: SingleDerivedPath -> ContextText
derivingPathText path =
  ContextText (renderDerivingPath path) (Set.singleton (StringContextElem_Path (SingleDerivedPath_Opaque (derivationFile path))))
  where
    derivationFile = \case
      SingleDerivedPath_Opaque storePath -> storePath
      SingleDerivedPath_Built drvPath _ -> derivationFile drvPath

-- | A list of command line arguments or paths as the value of one
-- environment variable.
argumentLines :: [ContextText] -> ContextText
argumentLines = intercalateContext "\n"

fromArgumentLines :: Text -> [Text]
fromArgumentLines = filter (not . T.null) . T.lines

-- | The texts as lines in @NAME@, and in @NAMEContext@ a line per text with
-- its context's paths, since a builder's environment loses the context.
-- Nix replaces the outputs' placeholders with their paths before the
-- builder runs.
contextLinesEnvironment :: Text -> [ContextText] -> [(Text, ContextText)]
contextLinesEnvironment name texts =
  [ (name, argumentLines texts)
  , (name <> "Context", intercalateContext "\n" (map contextPaths texts))
  ]
  where
    contextPaths text = intercalateContext " " (map contextPath (Set.toList (textContext text)))
    contextPath = \case
      StringContextElem_Path path -> rendered path
      StringContextElem_DrvDeep drvPath ->
        error $ "a builder can't get the closure of a derivation as context: " <> T.unpack (storePathToText storeDir drvPath)

-- | The texts that 'contextLinesEnvironment' gave the builder, with their
-- context.
contextLinesFromEnvironment :: Text -> IO [ContextText]
contextLinesFromEnvironment name = do
  texts <- T.lines . T.pack <$> getEnv (T.unpack name)
  contextLines <- T.lines . T.pack <$> getEnv (T.unpack (name <> "Context"))
  let contextOf line = Set.fromList . map (StringContextElem_Path . SingleDerivedPath_Opaque) <$> traverse parseStorePath (T.words line)
  -- T.lines drops a last line that is empty: a text without context.
  either fail pure $ for (zip texts (contextLines <> repeat "")) $ \(text, line) -> ContextText text <$> contextOf line

contentAddressed :: ContentAddressMethod -> ContentAddressedDerivationOutput
contentAddressed method = ContentAddressedDerivationOutput
  { caMethod = method
  , caHashAlgo = Some HashAlgo_SHA256
  }

-- | The output of a library unit's plan derivation next to @out@: the
-- unit's module map.
modulesOutput :: OutputName
modulesOutput = OutputName $ bad "modules"

-- | The output of a configure derivation next to @out@: Cabal's
-- configuration of the unit, which changes with the package databases
-- that it was configured against. Compile derivations take @out@ only.
configurationOutput :: OutputName
configurationOutput = OutputName $ bad "configuration"

-- | The output of a library's configure derivation with its package
-- database entry from before it's built, for a library whose installed
-- entry has include directories that the plan doesn't know.
registrationOutput :: OutputName
registrationOutput = OutputName $ bad "registration"

-- | The output of a library's configure derivation with the headers of
-- its @install-includes@, which its configured entry names.
headersOutput :: OutputName
headersOutput = OutputName $ bad "headers"

-- | The output of a package's skeleton derivation with the list of all of
-- the package's files.
packageFilesOutput :: OutputName
packageFilesOutput = OutputName $ bad "package-files"

builtOutput :: OutputName -> SingleDerivedPath -> SingleDerivedPath
builtOutput outputName derivation = SingleDerivedPath_Built derivation outputName

-- | Caches don't have the outputs of cabal-sandstone's derivations, and
-- Nix would ask every substituter about every content-addressed one.
disallowSubstitutes :: (Text, ContextText)
disallowSubstitutes = ("allowSubstitutes", "")

builderDerivation
  :: Builders
  -> Tools
  -> Text
  -- ^ The derivation's name. With a 'DerivationOutput' it must end in
  -- @.drv@.
  -> OutputKind
  -> BuilderKind
  -> [(Text, ContextText)]
  -- ^ The environment, next to the builders and the tools. Its context
  -- gives the derivation its inputs.
  -> ContextDerivation DerivationOutputs
builderDerivation builders tools derivationName outputKind kind environment = ContextDerivation
  { contextDerivationName = bad derivationName
  , contextDerivationOutputs = case outputKind of
      ValueOutput -> outputsFromList [out]
      ValueOutputs otherOutputs -> outputsFromList (out : otherOutputs)
      DerivationOutput valueOutputs -> DerivationType_ContentAddressing :=> Map.fromList
        ( (out, contentAddressed ContentAddressMethod_Text)
            : [(valueOutput, contentAddressed ContentAddressMethod_NixArchive) | valueOutput <- valueOutputs]
        )
  , contextDerivationPlatform = "x86_64-linux"
  , contextDerivationBuilder = renderStorePath (builderStorePath builders kind) <> textWithoutContext ("/bin/cabal-sandstone-" <> builderKindName kind)
  , contextDerivationArgs = V.empty
  , contextDerivationEnv = Map.fromList $
      [ ("name", textWithoutContext derivationName)
      , ("system", "x86_64-linux")
      , ("PATH", renderStorePath (coreutils tools) <> "/bin")
      , ("LANG", "C.UTF-8")
      , disallowSubstitutes
      ]
      <> (case outputKind of
            ValueOutput -> [outputVariable out]
            ValueOutputs otherOutputs -> map outputVariable (out : otherOutputs)
            DerivationOutput _ -> [("requiredSystemFeatures", "builder-rpc-v0")])
      <> [ (T.pack (builderVariable written), renderStorePath (builderStorePath builders written))
         | written <- writtenBuilderKinds kind
         ]
      <> toolEnvironment tools
      <> environment
  }
  where
    outputVariable outputName = (outputNameToText outputName, textWithoutContext $ renderPlaceholder $ createPlaceholder outputName)

-- | Run a builder with its standard output line-buffered. Nix prints a
-- builder's lines as they come, and a block-buffered pipe holds them until
-- the builder exits.
runBuilder :: IO () -> IO ()
runBuilder builder = do
  hSetBuffering stdout LineBuffering
  builder
