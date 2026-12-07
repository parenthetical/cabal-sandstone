-- | Shows a @nix build@ by unit and module, as cabal shows its builds,
-- instead of Nix's line per derivation and every build's log. It reads
-- Nix's @--log-format internal-json@ log.
module CabalSandstone.BuildOutput
  ( OutputStyle (..)
  , outputStyleFromEnvironment
  , PlanUnit (..)
  , NixBuildResult (..)
  , runNixBuild
  ) where

import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (evaluate, try, SomeException)
import Control.Monad (forM_, unless, when)
import Data.Aeson (Value, (.:))
import Data.Aeson qualified as Aeson
import Data.Aeson.Types (Parser, parseMaybe, withObject)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)
import Data.Text.IO qualified as T
import GHC.Clock (getMonotonicTime)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.IO (Handle, hFlush, hGetContents, hIsEOF, hIsTerminalDevice, hSetBuffering, hSetEncoding, BufferMode (..), stderr, utf8)
import System.Process (CreateProcess (..), StdStream (..), createProcess, proc, waitForProcess)
import Text.Printf (printf)

-- | @CABAL_SANDSTONE_OUTPUT@.
data OutputStyle
  = -- | @units@, the default: a line when a unit starts and when it's
    -- installed, a line per module of a local unit, and local units'
    -- compiler output.
    UnitLines
  | -- | @nix@: Nix's own progress bar.
    NixProgressBar
  | -- | @logs@: every build's log, as @nix build -L@ prints it. The tests
    -- read its @building '…'@ lines.
    NixBuildLogs
  deriving (Eq, Show)

outputStyleFromEnvironment :: IO OutputStyle
outputStyleFromEnvironment =
  lookupEnv "CABAL_SANDSTONE_OUTPUT" >>= \case
    Nothing -> pure UnitLines
    Just "" -> pure UnitLines
    Just "units" -> pure UnitLines
    Just "nix" -> pure NixProgressBar
    Just "logs" -> pure NixBuildLogs
    Just other -> fail $ "CABAL_SANDSTONE_OUTPUT is " <> show other <> ", not one of units, nix or logs"

data PlanUnit = PlanUnit
  { planUnitId :: Text
  -- ^ As GHC's @-this-unit-id@ has it.
  , planUnitStoreName :: Text
  -- ^ The name that the unit's derivations start with.
  , planUnitDisplayName :: Text
  -- ^ Such as @aeson-2.3.3.0 (lib)@, as cabal's plan shows it.
  , planUnitLocal :: Bool
  }

-- | How a @nix build@ ended.
data NixBuildResult
  = -- | What nix printed on standard output.
    NixBuildSucceeded String
  | -- | The derivations that Nix reported as "path '…' is not valid", which
    -- a garbage collection deleted while Nix's build trace still names them.
    NixBuildFailed ExitCode (Set Text)

-- | Runs @nix ARGUMENTS@, a build that prints its output paths, and shows
-- its progress in the given style.
runNixBuild :: OutputStyle -> [PlanUnit] -> [String] -> IO NixBuildResult
runNixBuild style planUnits arguments = case style of
  UnitLines -> renderedBuild planUnits arguments
  NixProgressBar -> nixWithProgressBar arguments
  NixBuildLogs -> nixWithBuildLogs (arguments <> ["-L"])

-- | Runs nix with its standard error on ours, since Nix draws its progress
-- bar only on a terminal. So it can't report invalid derivations.
nixWithProgressBar :: [String] -> IO NixBuildResult
nixWithProgressBar arguments = do
  (_, Just nixOutput, _, nixProcess) <- createProcess (proc "nix" arguments){std_out = CreatePipe}
  printedOutput <- hGetContents nixOutput
  _ <- evaluate (length printedOutput)
  nixExit <- waitForProcess nixProcess
  pure (nixBuildResult nixExit printedOutput Set.empty)

-- | Runs nix and copies its standard error to ours line by line, reading the
-- derivations that Nix reports as not valid.
nixWithBuildLogs :: [String] -> IO NixBuildResult
nixWithBuildLogs arguments = do
  (_, Just nixOutput, Just nixLog, nixProcess) <-
    createProcess (proc "nix" arguments){std_out = CreatePipe, std_err = CreatePipe}
  printedOutputVariable <- newEmptyMVar
  _ <- forkIO $ do
    printedOutput <- hGetContents nixOutput
    _ <- evaluate (length printedOutput)
    putMVar printedOutputVariable printedOutput
  invalidDerivationsVariable <- newIORef Set.empty
  forEachLine nixLog $ \line -> do
    BS8.hPutStrLn stderr line
    forM_ (invalidDerivation (withoutEscapes (decodeUtf8With lenientDecode line))) $ \path ->
      modifyIORef' invalidDerivationsVariable (Set.insert path)
  hFlush stderr
  nixExit <- waitForProcess nixProcess
  printedOutput <- takeMVar printedOutputVariable
  nixBuildResult nixExit printedOutput <$> readIORef invalidDerivationsVariable

nixBuildResult :: ExitCode -> String -> Set Text -> NixBuildResult
nixBuildResult nixExit printedOutput invalidDerivations = case nixExit of
  ExitSuccess -> NixBuildSucceeded printedOutput
  failure -> NixBuildFailed failure invalidDerivations

renderedBuild :: [PlanUnit] -> [String] -> IO NixBuildResult
renderedBuild planUnits arguments = do
  hSetEncoding stderr utf8
  hSetBuffering stderr (BlockBuffering Nothing)
  terminal <- hIsTerminalDevice stderr
  (_, Just nixOutput, Just nixLog, nixProcess) <-
    createProcess (proc "nix" (arguments <> ["--log-format", "internal-json"])){std_out = CreatePipe, std_err = CreatePipe}
  printedOutputVariable <- newEmptyMVar
  _ <- forkIO $ do
    printedOutput <- hGetContents nixOutput
    _ <- evaluate (length printedOutput)
    putMVar printedOutputVariable printedOutput
  started <- getMonotonicTime
  state <- newIORef (initialState started)
  let output = Output{outputTerminal = terminal, outputUnits = unitIndex planUnits}
  forEachLine nixLog (handleEvent output state . parseLine)
  nixExit <- waitForProcess nixProcess
  printedOutput <- takeMVar printedOutputVariable
  finish output state nixExit
  nixBuildResult nixExit printedOutput . invalidDerivations <$> readIORef state

forEachLine :: Handle -> (BS.ByteString -> IO ()) -> IO ()
forEachLine handle handler = loop
  where
    loop = do
      atEnd <- hIsEOF handle
      unless atEnd $ do
        handler =<< BS8.hGetLine handle
        loop

-- * Nix's log

data NixEvent
  = BuildStarted Integer Text
  -- ^ An activity id and the derivation's path.
  | LogLine Integer Text
  | Stopped Integer
  | Message Int Text
  -- ^ A level and the text.
  | NotJson Text
  | OtherEvent

-- Nix's ActivityType and ResultType (src/libutil/include/nix/util/logging.hh).
activityTypeBuild, resultTypeBuildLogLine :: Int
activityTypeBuild = 105
resultTypeBuildLogLine = 101

parseLine :: BS.ByteString -> NixEvent
parseLine line = case BS.stripPrefix "@nix " line of
  Just json -> fromMaybe OtherEvent (Aeson.decodeStrict json >>= parseMaybe parseEvent)
  Nothing -> NotJson (decodeUtf8With lenientDecode line)

parseEvent :: Value -> Parser NixEvent
parseEvent = withObject "nix log event" $ \event -> do
  action <- event .: "action"
  case action :: Text of
    "start" -> do
      activity <- event .: "id"
      activityType <- event .: "type"
      if activityType == activityTypeBuild
        then do
          fields <- event .: "fields"
          case fields of
            Aeson.String derivationPath : _ -> pure (BuildStarted activity derivationPath)
            _ -> fail "a build without a derivation"
        else pure OtherEvent
    "stop" -> Stopped <$> event .: "id"
    "result" -> do
      activity <- event .: "id"
      resultType <- event .: "type"
      if resultType == resultTypeBuildLogLine
        then do
          fields <- event .: "fields"
          case fields of
            [line] -> pure (LogLine activity line)
            _ -> pure OtherEvent
        else pure OtherEvent
    "msg" -> Message <$> event .: "level" <*> event .: "msg"
    _ -> pure OtherEvent

-- * What the build does

data BuildKind
  = ModuleCompile Text (Maybe PlanUnit)
  -- ^ The module and its unit.
  | UnitStep UnitStepKind PlanUnit
  | ProjectDerivations
  -- ^ The derivation that writes every unit's derivations.
  | ProjectResult
  | OtherBuild Text

data UnitStepKind = Source | Skeleton | Configure | Registration | UnitPlan | ModuleTree | Install
  deriving (Eq)

data Build = Build
  { buildDerivation :: Text
  , buildKind :: BuildKind
  , buildLog :: [Text]
  -- ^ Last line first.
  }

data UnitIndex = UnitIndex
  { unitsById :: Map Text PlanUnit
  , unitsByStoreName :: [(Text, PlanUnit)]
  -- ^ Longest name first, so that a unit's name wins over a prefix of it.
  }

unitIndex :: [PlanUnit] -> UnitIndex
unitIndex planUnits =
  UnitIndex
    { unitsById = Map.fromList [(planUnitId unit, unit) | unit <- planUnits]
    , unitsByStoreName = sortOn (Down . T.length . fst) [(planUnitStoreName unit, unit) | unit <- planUnits]
    }

-- | The derivation's name: its store path's name without @.drv@.
derivationName :: Text -> Text
derivationName path =
  let fileName = T.takeWhileEnd (/= '/') path
      withoutHash = T.drop 1 (T.dropWhile (/= '-') fileName)
   in fromMaybe withoutHash (T.stripSuffix ".drv" withoutHash)

classify :: UnitIndex -> Text -> IO BuildKind
classify units path
  | Just moduleName <- T.stripPrefix "compile-" name = ModuleCompile moduleName <$> compiledUnit
  | name == "project.drv" = pure ProjectDerivations
  | name == "project" = pure ProjectResult
  | otherwise = pure $ fromMaybe (OtherBuild name) $ listToMaybe
      [ UnitStep step unit
      | (storeName, unit) <- unitsByStoreName units
      , Just step <- [unitStep storeName]
      ]
  where
    name = derivationName path
    unitStep storeName
      | name == storeName = Just Install
      | name == storeName <> ".drv" = Just UnitPlan
      | Just suffix <- T.stripPrefix (storeName <> "-") name = Just $ case suffix of
          "source" -> Source
          "skeleton" -> Skeleton
          "configured" -> Configure
          "modules" -> ModuleTree
          _ -> Registration
      | otherwise = Nothing
    -- A compile derivation names its unit only in GHC's arguments.
    compiledUnit = do
      contents <- try (T.readFile (T.unpack path))
      pure $ case contents :: Either SomeException Text of
        Right text
          | (_, rest) <- T.breakOn thisUnitId text
          , not (T.null rest) ->
              Map.lookup (T.takeWhile (/= '"') (T.drop (T.length thisUnitId) rest)) (unitsById units)
        _ -> Nothing
    thisUnitId = "\"-this-unit-id\",\""

-- * Rendering

data Output = Output
  { outputTerminal :: Bool
  , outputUnits :: UnitIndex
  }

data State = State
  { running :: Map Integer Build
  , finishedBuilds :: Map Text Build
  -- ^ By derivation path, for the log of a build that failed.
  , pendingFinished :: [Build]
  -- ^ Builds that stopped; Nix names a failed build after it stops.
  , failedDerivations :: Set Text
  , invalidDerivations :: Set Text
  , unitsStarted :: Set Text
  , modulesCompiled :: Map Text Int
  , unitsInstalled :: Int
  , startedAt :: Double
  }

initialState :: Double -> State
initialState started =
  State
    { running = Map.empty
    , finishedBuilds = Map.empty
    , pendingFinished = []
    , failedDerivations = Set.empty
    , invalidDerivations = Set.empty
    , unitsStarted = Set.empty
    , modulesCompiled = Map.empty
    , unitsInstalled = 0
    , startedAt = started
    }

handleEvent :: Output -> IORef State -> NixEvent -> IO ()
handleEvent output stateVariable event = do
  -- Nix names a failed build in a message after the build stops, and
  -- only stops of other activities come between.
  case event of
    BuildStarted _ _ -> flushFinished output stateVariable
    LogLine _ _ -> flushFinished output stateVariable
    NotJson _ -> flushFinished output stateVariable
    _ -> pure ()
  case event of
    BuildStarted activity path -> do
      kind <- classify (outputUnits output) path
      state <- readIORef stateVariable
      writeIORef stateVariable state{running = Map.insert activity (Build path kind []) (running state)}
      forM_ (workingUnit kind) $ \unit ->
        unless (Set.member (planUnitId unit) (unitsStarted state)) $ do
          modifyIORef' stateVariable $ \current -> current{unitsStarted = Set.insert (planUnitId unit) (unitsStarted current)}
          printLines ["Building " <> bold output (planUnitDisplayName unit)]
      case kind of
        ModuleCompile moduleName (Just unit)
          | planUnitLocal unit ->
              printLines ["Compiling " <> moduleName <> dim output (" (" <> planUnitDisplayName unit <> ")")]
        _ -> pure ()
    LogLine activity line ->
      modifyIORef' stateVariable $ \state ->
        state{running = Map.adjust (\build -> build{buildLog = line : take 2000 (buildLog build)}) activity (running state)}
    Stopped activity -> do
      state <- readIORef stateVariable
      forM_ (Map.lookup activity (running state)) $ \build -> do
        writeIORef stateVariable state
          { running = Map.delete activity (running state)
          , finishedBuilds = Map.insert (buildDerivation build) build (finishedBuilds state)
          , pendingFinished = build : pendingFinished state
          }
    Message level text -> handleMessage output stateVariable level text
    NotJson line -> printLines [line]
    OtherEvent -> pure ()

-- | The unit whose modules this build compiles or links. Its other steps,
-- such as configuring and planning, also run for units that turn out to
-- be built already.
workingUnit :: BuildKind -> Maybe PlanUnit
workingUnit = \case
  ModuleCompile _ unit -> unit
  UnitStep Install unit -> Just unit
  _ -> Nothing

-- | Reports the builds that stopped and that Nix didn't name as failed.
flushFinished :: Output -> IORef State -> IO ()
flushFinished output stateVariable = do
  state <- readIORef stateVariable
  let finished = reverse (pendingFinished state)
  unless (null finished) $ do
    writeIORef stateVariable state{pendingFinished = []}
    forM_ finished $ \build ->
      unless (Set.member (buildDerivation build) (failedDerivations state)) $
        reportFinished output stateVariable build

reportFinished :: Output -> IORef State -> Build -> IO ()
reportFinished output stateVariable build = case buildKind build of
  ModuleCompile _ unit -> do
    forM_ unit $ \compiled ->
      modifyIORef' stateVariable $ \state ->
        state{modulesCompiled = Map.insertWith (+) (planUnitId compiled) 1 (modulesCompiled state)}
    -- GHC's warnings, for the units of the project.
    when (maybe False planUnitLocal unit && not (null (buildLog build))) $
      printLines (reverse (buildLog build))
  UnitStep Install unit -> do
    state <- readIORef stateVariable
    writeIORef stateVariable state{unitsInstalled = unitsInstalled state + 1}
    let compiled = Map.findWithDefault 0 (planUnitId unit) (modulesCompiled state)
        detail
          | compiled == 1 = ", 1 module compiled"
          | compiled > 1 = ", " <> T.pack (show compiled) <> " modules compiled"
          | otherwise = ""
    printLines [green output "Completed " <> bold output (planUnitDisplayName unit) <> detail]
  _ -> pure ()

handleMessage :: Output -> IORef State -> Int -> Text -> IO ()
handleMessage output stateVariable level text
  | level > 1 = pure ()
  | "Ignoring dynamic derivation" `T.isInfixOf` plain = pure ()
  | level == 1 = printLines [shown]
  -- The caller builds the derivation again and retries, and reports the
  -- error if the retry fails too.
  | Just invalidPath <- invalidDerivation plain =
      modifyIORef' stateVariable (\state -> state{invalidDerivations = Set.insert invalidPath (invalidDerivations state)})
  | Just failedPath <- failedDerivation plain = do
      state <- readIORef stateVariable
      writeIORef stateVariable state{failedDerivations = Set.insert failedPath (failedDerivations state)}
      -- Nix reports a failed build in several messages, and the builds
      -- that depend on it as failed too.
      if Set.member failedPath (failedDerivations state) || "dependenc" `T.isInfixOf` reason
        then pure ()
        else do
          let failedBuild = Map.lookup failedPath (finishedBuilds state)
              description = maybe (derivationName failedPath) (describe . buildKind) failedBuild
          printLines $
            (red output "Failed: " <> description <> maybe "" (\r -> " (" <> r <> ")") (nonEmpty reason))
              : maybe [] (reverse . buildLog) failedBuild
  | otherwise = printLines [shown]
  where
    plain = withoutEscapes text
    shown = if outputTerminal output then text else plain
    reason = case T.breakOn "Reason: " plain of
      (_, rest) | not (T.null rest) -> T.strip (T.takeWhile (/= '\n') (T.drop (T.length "Reason: ") rest))
      _ -> ""
    nonEmpty value = if T.null value then Nothing else Just (fromMaybe value (T.stripSuffix "." value))

-- | The derivation of "Cannot build '…'.", "builder for '…' failed" or
-- "build of resolved derivation '…' failed".
failedDerivation :: Text -> Maybe Text
failedDerivation plain = listToMaybe (mapMaybe quotedAfter ["Cannot build '", "builder for '", "build of resolved derivation '"])
  where
    quotedAfter prefix = case T.breakOn prefix plain of
      (_, rest) | not (T.null rest) -> Just (T.takeWhile (/= '\'') (T.drop (T.length prefix) rest))
      _ -> Nothing

-- | The derivation of "path '….drv' is not valid".
invalidDerivation :: Text -> Maybe Text
invalidDerivation plain = case T.breakOn "path '" plain of
  (_, rest) | not (T.null rest) ->
    let (path, afterPath) = T.breakOn "'" (T.drop (T.length "path '") rest)
     in if ".drv" `T.isSuffixOf` path && "' is not valid" `T.isPrefixOf` afterPath then Just path else Nothing
  _ -> Nothing

withoutEscapes :: Text -> Text
withoutEscapes text = case T.breakOn "\ESC[" text of
  (before, rest)
    | T.null rest -> before
    | otherwise -> before <> withoutEscapes (T.drop 1 (T.dropWhile (\c -> c /= 'm' && c /= 'K') (T.drop 2 rest)))

describe :: BuildKind -> Text
describe = \case
  ModuleCompile moduleName unit -> moduleName <> maybe "" (\compiled -> " (" <> planUnitDisplayName compiled <> ")") unit
  UnitStep step unit -> stepVerb step <> " " <> planUnitDisplayName unit
  ProjectDerivations -> "planning the units"
  ProjectResult -> "linking the result"
  OtherBuild name -> name

stepVerb :: UnitStepKind -> Text
stepVerb = \case
  Source -> "unpacking"
  Skeleton -> "reading"
  Configure -> "configuring"
  Registration -> "registering"
  UnitPlan -> "planning"
  ModuleTree -> "collecting"
  Install -> "linking"

printLines :: [Text] -> IO ()
printLines lines' = do
  mapM_ (T.hPutStrLn stderr) lines'
  hFlush stderr

finish :: Output -> IORef State -> ExitCode -> IO ()
finish output stateVariable nixExit = do
  flushFinished output stateVariable
  state <- readIORef stateVariable
  now <- getMonotonicTime
  let compiled = sum (Map.elems (modulesCompiled state))
      elapsed = T.pack (printf "%.1f s" (now - startedAt state))
  case nixExit of
    ExitSuccess
      | unitsInstalled state == 0 && compiled == 0 -> T.hPutStrLn stderr "Up to date"
      | otherwise ->
          T.hPutStrLn stderr $
            "Built " <> plural (unitsInstalled state) "unit" <> ", compiled " <> plural compiled "module" <> " in " <> elapsed
    ExitFailure _ -> pure ()
  hFlush stderr
  where
    plural count noun = T.pack (show count) <> " " <> noun <> (if count == 1 then "" else "s")

bold, dim, green, red :: Output -> Text -> Text
bold = escape "1"
dim = escape "2"
green = escape "32"
red = escape "31;1"

escape :: Text -> Output -> Text -> Text
escape code output text
  | outputTerminal output = "\ESC[" <> code <> "m" <> text <> "\ESC[0m"
  | otherwise = text
