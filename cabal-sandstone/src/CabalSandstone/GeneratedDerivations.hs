-- | Rebuilds generated derivations that a garbage collection deleted but
-- Nix's build trace still names. Nix doesn't check them when it resolves
-- @plan.drv.drv^out^out@, but it does for a one-level @plan.drv.drv^out@.
module CabalSandstone.GeneratedDerivations
  ( rebuildGeneratedDerivations
  ) where

import Data.Aeson (FromJSON (..), withObject, (.!=), (.:), (.:?))
import Data.Aeson qualified as Aeson
import Data.Aeson.Types (Parser)
import Data.ByteString qualified as BS
import Data.List (isSuffixOf)
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempFile)
import System.Process (CreateProcess (..), StdStream (..), createProcess, proc, waitForProcess)

-- | A derivation's input derivations by file name, each with the outputs
-- that the derivation takes a derivation from: its dynamic outputs.
type DynamicInputs = Map Text (Set Text)

newtype ShownDerivations = ShownDerivations (Map Text DynamicInputs)

instance FromJSON ShownDerivations where
  parseJSON = withObject "nix derivation show" $ \shownDerivations -> do
    derivations <- shownDerivations .: "derivations"
    ShownDerivations <$> traverse dynamicInputs derivations
    where
      dynamicInputs = withObject "derivation" $ \derivation -> do
        inputs <- derivation .: "inputs"
        inputDerivations <- inputs .: "drvs"
        traverse dynamicOutputNames (inputDerivations :: Map Text Aeson.Value)
      dynamicOutputNames = withObject "input derivation" $ \input -> do
        dynamicOutputs <- input .:? "dynamicOutputs" .!= (Map.empty :: Map Text Aeson.Value)
        pure (Map.keysSet dynamicOutputs)

newtype BuiltOutputs = BuiltOutputs [FilePath]

instance FromJSON BuiltOutputs where
  parseJSON = withObject "nix build result" $ \result ->
    BuiltOutputs . Map.elems <$> (result .: "outputs" :: Parser (Map Text FilePath))

-- | Builds the project's nested inputs one level deep, the least nested
-- first, since one can depend on another's output. After each depth it
-- reads the derivations that the builds generated, since a deeper input
-- can be in one of them. Stops at the first failing @nix@ command, and the
-- caller's retry reports the error.
rebuildGeneratedDerivations :: [String] -> FilePath -> IO ()
rebuildGeneratedDerivations nixArguments projectDerivation =
  rebuildFrom Set.empty Map.empty (Set.singleton (T.pack (takeFileName projectDerivation), "out")) [projectDerivation]
  where
    storeDirectory = takeDirectory projectDerivation

    rebuildFrom builtInputs shownSoFar extraInputs derivationsToScan = do
      maybeNewlyShown <-
        if null derivationsToScan
          then pure (Just (ShownDerivations Map.empty))
          else nixJson (["derivation", "show", "--recursive"] <> derivationsToScan)
      case maybeNewlyShown of
        Nothing -> pure ()
        Just (ShownDerivations newlyShown) -> do
          let derivations = shownSoFar <> newlyShown
              nestedInputs = (extraInputs <> allNestedInputs derivations) `Set.difference` builtInputs
              depths = nestedInputDepths derivations
              inputsByDepth =
                Map.toAscList $ Map.fromListWith (<>)
                  [ (Map.findWithDefault 0 derivation depths, [input])
                  | input@(derivation, _) <- Set.toList nestedInputs
                  ]
          case inputsByDepth of
            [] -> pure ()
            (_, shallowestInputs) : _ -> do
              built <- nixJson (["build", "--no-link", "--json"] <> map oneLevelDerivingPath shallowestInputs)
              case built of
                Nothing -> pure ()
                Just results ->
                  rebuildFrom
                    (builtInputs <> Set.fromList shallowestInputs)
                    derivations
                    Set.empty
                    [output | BuiltOutputs outputs <- results, output <- outputs, ".drv" `isSuffixOf` output]

    oneLevelDerivingPath (derivation, output) = storeDirectory </> T.unpack derivation <> "^" <> T.unpack output

    -- Reads nix's output as bytes: derivations in nixpkgs have UTF-8 text
    -- in their environments.
    nixJson :: FromJSON result => [String] -> IO (Maybe result)
    nixJson arguments = withSystemTempFile "nix-errors" $ \errorsFile errorsHandle -> do
      (_, Just nixOutput, _, nixProcess) <-
        createProcess (proc "nix" (nixArguments <> arguments)){std_out = CreatePipe, std_err = UseHandle errorsHandle}
      printed <- BS.hGetContents nixOutput
      exitCode <- waitForProcess nixProcess
      case exitCode of
        ExitFailure _ -> do
          hPutStrLn stderr $ "nix " <> unwords arguments <> " failed while building the generated derivations again:"
          BS.hPut stderr =<< BS.readFile errorsFile
          pure Nothing
        ExitSuccess -> case Aeson.eitherDecodeStrict printed of
          Right result -> pure (Just result)
          Left decodeError -> do
            hPutStrLn stderr $ "can't read the output of nix " <> unwords (take 2 arguments) <> ": " <> decodeError
            pure Nothing

allNestedInputs :: Map Text DynamicInputs -> Set (Text, Text)
allNestedInputs derivations =
  Set.fromList
    [ (input, output)
    | inputs <- Map.elems derivations
    , (input, outputs) <- Map.toList inputs
    , output <- Set.toList outputs
    ]

-- | The most nested inputs on a path through each derivation's closure.
nestedInputDepths :: Map Text DynamicInputs -> Map Text Int
nestedInputDepths derivations = depths
  where
    depths = Map.map depthOf derivations
    depthOf inputs =
      maximum
        ( 0
            : [ Map.findWithDefault 0 input depths + (if Set.null outputs then 0 else 1)
              | (input, outputs) <- Map.toList inputs
              ]
        )
