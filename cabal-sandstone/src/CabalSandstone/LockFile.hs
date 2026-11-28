-- | The lock file gives the hash of each @source-repository-package@ of
-- the project, which @cabal.project@ does not have. With the hash, the
-- repository's source is the output of a derivation.
--
-- > { "source-repository-packages":
-- >     [ { "location": "https://github.com/owner/repository"
-- >       , "tag": "0123abc"
-- >       , "sha256": "the sha256 that nix-prefetch-git prints for the tag"
-- >       }
-- >     ]
-- > }
module CabalSandstone.LockFile
  ( LockedRepository (..)
  , readLockFile
  , GitTools (..)
  , gitToolsFromEnvironment
  , repositoryDerivation
  , repositoryLines
  , parseRepositoryLines
  ) where

import Crypto.Hash (Digest, SHA256)
import Data.Aeson (FromJSON (..), eitherDecodeFileStrict, withObject, (.!=), (.:), (.:?))
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Dependent.Sum (DSum (..))
import Data.Vector qualified as V
import System.Nix.StringContext
import System.Environment (lookupEnv)
import System.Nix.ContentAddress
import System.Nix.Derivation
import System.Nix.Hash
import System.Nix.StorePath (StorePath, storePathToText)
import System.Nix.StorePath.ContentAddressed (makeFixedOutputPath)

import Sandstone.RemoteStore (storeDir)
import Sandstone.WriteDerivation (bad, bashBuilderScript, out)
import CabalSandstone.Tools


import CabalSandstone.Derivations (argumentLines, fromArgumentLines)

data LockedRepository = LockedRepository
  { location :: Text
  , tag :: Text
  , treeSha256 :: Text
  -- ^ The hash of the checked-out files, in base 32 or base 16.
  }

instance FromJSON LockedRepository where
  parseJSON = withObject "source-repository-package" $ \fields ->
    LockedRepository <$> fields .: "location" <*> fields .: "tag" <*> fields .: "sha256"

newtype LockFile = LockFile [LockedRepository]

instance FromJSON LockFile where
  parseJSON = withObject "lock file" $ \fields ->
    LockFile <$> fields .:? "source-repository-packages" .!= []

readLockFile :: FilePath -> IO [LockedRepository]
readLockFile path = do
  decoded <- eitherDecodeFileStrict path
  case decoded of
    Left problem -> fail $ "could not read the lock file " <> path <> ": " <> problem
    Right (LockFile repositories) -> pure repositories

data GitTools = GitTools
  { git :: StorePath
  , caCertificates :: StorePath
  }

gitToolsFromEnvironment :: IO GitTools
gitToolsFromEnvironment = GitTools <$> tool "CABAL_SANDSTONE_GIT" <*> tool "CABAL_SANDSTONE_CACERT"
  where
    tool variable = do
      value <- lookupEnv variable
      case value of
        Nothing -> fail $ "the environment variable " <> variable <> " is not set, and fetching a source-repository-package needs it"
        Just path -> either fail pure $ parseStorePath $ T.pack path

-- | The derivation that fetches a repository's tag with git. Its output
-- has the files of that commit without the @.git@ directory, which is
-- what nixpkgs' @fetchgit@ produces.
repositoryDerivation :: Tools -> GitTools -> LockedRepository -> Either String (ContextDerivation DerivationOutputs)
repositoryDerivation tools gitTools repository = do
  digest <-
    (if T.length (treeSha256 repository) == 64 then decodeDigestWith Base16 else decodeDigestWith NixBase32)
      (treeSha256 repository)
      :: Either String (Digest SHA256)
  let hash = HashAlgo_SHA256 :=> digest
      outputPath :: StorePath
      outputPath = makeFixedOutputPath storeDir ContentAddressMethod_NixArchive hash mempty (bad "source")
      store = renderStorePath
  pure ContextDerivation
    { contextDerivationName = bad "source"
    , contextDerivationOutputs = DerivationType_Fixed :=> Map.singleton out FixedDerivationOutput
        { fMethod = ContentAddressMethod_NixArchive
        , fHash = hash
        }
    , contextDerivationPlatform = "x86_64-linux"
    , contextDerivationBuilder = store (bash tools) <> "/bin/bash"
    , contextDerivationArgs = V.fromList
        [ "-c"
        , bashBuilderScript $ map textWithoutContext
            [ "set -eu"
            , "git init --quiet \"$NIX_BUILD_TOP/repository\""
            , "cd \"$NIX_BUILD_TOP/repository\""
            , "git fetch --quiet --depth 1 \"$location\" \"$tag\""
            , "git checkout --quiet FETCH_HEAD"
            , "rm -rf .git"
            , "mkdir \"$out\""
            , "cp -r ./. \"$out/\""
            ]
        ]
    , contextDerivationEnv = Map.fromList
        [ ("name", "source")
        -- The derivation's own output, which isn't an input.
        , ("out", textWithoutContext (storePathToText storeDir outputPath))
        , ("location", textWithoutContext (location repository))
        , ("tag", textWithoutContext (tag repository))
        , ("PATH", store (git gitTools) <> "/bin:" <> store (coreutils tools) <> "/bin")
        , ("HOME", "/homeless-shelter")
        , ("GIT_SSL_CAINFO", store (caCertificates gitTools) <> "/etc/ssl/certs/ca-bundle.crt")
        , ("outputHash", textWithoutContext (encodeDigestWith Base16 digest))
        , ("outputHashAlgo", "sha256")
        , ("outputHashMode", "recursive")
        , ("system", "x86_64-linux")
        ]
    }

-- | The source directory of each locked repository, by location and
-- tag, as the value of an environment variable.
repositoryLines :: [(LockedRepository, ContextText)] -> ContextText
repositoryLines repositories =
  argumentLines
    [ textWithoutContext (location repository <> "\t" <> tag repository <> "\t") <> directory
    | (repository, directory) <- repositories
    ]

parseRepositoryLines :: Text -> Either String (Map (Text, Text) FilePath)
parseRepositoryLines text = Map.fromList <$> traverse parseLine (fromArgumentLines text)
  where
    parseLine line = case T.splitOn "\t" line of
      [repositoryLocation, repositoryTag, directory] -> Right ((repositoryLocation, repositoryTag), T.unpack directory)
      _ -> Left $ "not a locked repository: " <> T.unpack line
