-- | The derivations that have cabal-sandstone itself as their builder.
module CabalSandstone.Derivations
  ( OutputKind (..)
  , BuilderProgram (..)
  , builderProgramFromExecutable
  , builderDerivation
  , opaque
  , built
  , rendered
  , argumentLines
  , fromArgumentLines
  ) where

import Data.Dependent.Sum (DSum (..))
import Data.Map qualified as Map
import Data.Some (Some (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import System.Environment (getExecutablePath)
import System.Nix.ContentAddress
import System.Nix.Derivation
import System.Nix.DerivedPath
import System.Nix.Hash
import System.Nix.Placeholder
import System.Nix.StorePath

import Sandstone.RemoteStore (storeDir)
import Sandstone.WriteDerivation (bad, out, outputsFromList)

import CabalSandstone.Tools

data OutputKind
  = -- | The builder writes a file or directory to @$out@.
    ValueOutput
  | -- | The builder adds derivations to the store through the builder
    -- RPC and registers one of them as its output.
    DerivationOutput

-- | The cabal-sandstone executable as a store object.
data BuilderProgram = BuilderProgram
  { executable :: FilePath
  , executableStorePath :: StorePath
  }

builderProgramFromExecutable :: IO BuilderProgram
builderProgramFromExecutable = do
  path <- getExecutablePath
  case T.splitOn "/" (T.pack path) of
    "" : "nix" : "store" : object : _
      | Right storePath <- parseStorePath ("/nix/store/" <> object) ->
          pure $ BuilderProgram path storePath
    _ -> fail $ "cabal-sandstone runs as the builder of derivations, so it must be installed in the Nix store, but it is at " <> path

opaque :: StorePath -> SingleDerivedPath
opaque = SingleDerivedPath_Opaque

-- | The @out@ output of what the given path names.
built :: SingleDerivedPath -> SingleDerivedPath
built derivation = SingleDerivedPath_Built derivation out

-- | The text that Nix replaces with the store path when it builds a
-- derivation that has the path as an input.
rendered :: SingleDerivedPath -> Text
rendered = pathOrPlaceholderFromSingleDerivedPath storeDir

-- | A list of command line arguments or paths as the value of one
-- environment variable.
argumentLines :: [Text] -> Text
argumentLines = T.intercalate "\n"

fromArgumentLines :: Text -> [Text]
fromArgumentLines = filter (not . T.null) . T.lines

builderDerivation
  :: BuilderProgram
  -> Tools
  -> Text
  -- ^ The derivation's name. For a 'DerivationOutput' it must end in
  -- @.drv@.
  -> OutputKind
  -> [Text]
  -- ^ The arguments that select the builder.
  -> [SingleDerivedPath]
  -- ^ The inputs, next to the builder itself and its tools.
  -> [(Text, Text)]
  -> Derivation
builderDerivation program tools derivationName outputKind arguments inputPaths environment = Derivation
  { name = bad derivationName
  , outputs = case outputKind of
      ValueOutput -> outputsFromList [out]
      DerivationOutput -> DerivationType_ContentAddressing :=> Map.singleton out ContentAddressedDerivationOutput
        { caMethod = ContentAddressMethod_Text
        , caHashAlgo = Some HashAlgo_SHA256
        }
  , inputs = foldMap derivationInputsFromSingleDerivedPath $
      [ opaque (executableStorePath program)
      , opaque (bash tools)
      , opaque (coreutils tools)
      , opaque (lndir tools)
      ] <> inputPaths
  , platform = "x86_64-linux"
  , builder = T.pack (executable program)
  , args = V.fromList arguments
  , env = Map.fromList $
      [ ("name", derivationName)
      , ("system", "x86_64-linux")
      , ("PATH", renderStorePath (coreutils tools) <> "/bin")
      , ("LANG", "C.UTF-8")
      ]
      <> (case outputKind of
            ValueOutput -> [("out", renderPlaceholder $ createPlaceholder out)]
            DerivationOutput -> [("requiredSystemFeatures", "builder-rpc-v0")])
      <> toolEnvironment tools
      <> environment
  }
