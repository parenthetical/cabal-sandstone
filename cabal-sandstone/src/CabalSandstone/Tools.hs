-- | The store paths of the programs that the derivations' shell
-- scripts run.
module CabalSandstone.Tools
  ( Tools (..)
  , toolsFromEnvironment
  , wrapperVariable
  , toolEnvironment
  , parseStorePath
  , storeObjectOf
  , renderStorePath
  , pathInStoreText
  , pathWithStoreContext
  ) where

import Data.Char (isUpper, toUpper)
import Data.Text (Text)
import Data.Text qualified as T
import System.Environment (lookupEnv)
import System.Nix.StorePath
import System.Nix.StringContext

import Sandstone.RemoteStore (storeDir)

data Tools = Tools
  { bash :: StorePath
  , coreutils :: StorePath
  , lndir :: StorePath
  , configureScriptTools :: StorePath
  -- ^ A directory with @sh@, @sed@, @grep@, @awk@ and the other programs
  -- that a package's @./configure@ script runs.
  }

parseStorePath :: Text -> Either String StorePath
parseStorePath text =
  either (\invalid -> Left $ "not a store path: " <> T.unpack text <> ": " <> show invalid) Right $
    parsePathFromText storeDir text

renderStorePath :: StorePath -> ContextText
renderStorePath = storePathText storeDir

-- | Read the tools from the variables named by the given function,
-- which differ between the command line program and a builder.
toolsFromEnvironment :: (String -> String) -> IO Tools
toolsFromEnvironment variableName =
  Tools <$> tool "bash" <*> tool "coreutils" <*> tool "lndir" <*> tool "configureScriptTools"
  where
    tool name = do
      let variable = variableName name
      value <- lookupEnv variable
      case value of
        Nothing -> fail $ "the environment variable " <> variable <> " is not set"
        Just path -> either fail pure $ parseStorePath $ T.pack path

toolEnvironment :: Tools -> [(Text, ContextText)]
toolEnvironment tools =
  [ ("bash", renderStorePath (bash tools))
  , ("coreutils", renderStorePath (coreutils tools))
  , ("lndir", renderStorePath (lndir tools))
  , ("configureScriptTools", renderStorePath (configureScriptTools tools))
  ]

-- | The variable of the wrapper that names a tool, such as
-- @CABAL_SANDSTONE_CONFIGURE_SCRIPT_TOOLS@ for @configureScriptTools@.
wrapperVariable :: String -> String
wrapperVariable name = "CABAL_SANDSTONE_" <> concatMap upperSnakeCase name
  where
    upperSnakeCase character
      | isUpper character = ['_', character]
      | otherwise = [toUpper character]

storeObjectOf :: Text -> Either String StorePath
storeObjectOf path =
  either (\invalid -> Left $ T.unpack path <> " is not in the Nix store: " <> show invalid) (Right . fst) $
    parsePathAndSubpathFromText storeDir path

-- | A path in the store, with its store object as context.
pathInStoreText :: Text -> Either String ContextText
pathInStoreText path =
  either (\invalid -> Left $ T.unpack path <> " is not in the Nix store: " <> show invalid)
    (\(storeObject, subpath) -> Right $ renderStorePath storeObject <> textWithoutContext subpath)
    (parsePathAndSubpathFromText storeDir path)

-- | A path as text, with its store object as context when it's in the
-- store, as Nix's @builtins.storePath@ gives it.
pathWithStoreContext :: Text -> ContextText
pathWithStoreContext path = either (const (textWithoutContext path)) id (pathInStoreText path)
