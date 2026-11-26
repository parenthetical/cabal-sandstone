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
  ) where

import Data.Char (isUpper, toUpper)
import Data.Text (Text)
import Data.Text qualified as T
import System.Environment (lookupEnv)
import System.Nix.StorePath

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

renderStorePath :: StorePath -> Text
renderStorePath = storePathToText storeDir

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

toolEnvironment :: Tools -> [(Text, Text)]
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
storeObjectOf path = case T.splitOn "/" path of
  "" : "nix" : "store" : object : _ -> parseStorePath ("/nix/store/" <> object)
  _ -> Left $ T.unpack path <> " is not in the Nix store"
