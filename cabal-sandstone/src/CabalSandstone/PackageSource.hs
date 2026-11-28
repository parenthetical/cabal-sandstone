-- | The source of a package from Hackage as derivations: one that
-- downloads the tarball, with the hash from the package index, and one
-- that unpacks it.
module CabalSandstone.PackageSource
  ( tarballDerivation
  , unpackSourceBuilder
  , unpackSourceEnvironment
  ) where

import Codec.Archive.Tar qualified as Tar
import Codec.Compression.GZip qualified as GZip
import Control.Monad (forM_, when)
import Crypto.Hash (Digest, SHA256)
import Data.ByteString.Lazy qualified as LBS
import Data.Dependent.Sum (DSum (..))
import Data.List qualified as List
import Data.Map qualified as Map
import Data.Text (Text)
import System.Directory
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.Nix.ContentAddress
import System.Nix.Derivation
import System.Nix.Hash
import System.Nix.StorePath (StorePath, storePathToText)
import System.Nix.StringContext
import System.Nix.StorePath.ContentAddressed (makeFixedOutputPath)
import System.Process (callProcess)

import Sandstone.RemoteStore (storeDir)
import Sandstone.WriteDerivation (bad, out)

-- | The derivation that downloads a file with Nix's own fetcher, and
-- the store path of the file.
tarballDerivation
  :: Text
  -- ^ The derivation's name, which is also the file's.
  -> Text
  -> Text
  -- ^ The SHA-256 hash of the file, in base 16.
  -> Either String (ContextDerivation DerivationOutputs, StorePath)
tarballDerivation fileName url sha256 = do
  digest <- decodeDigestWith Base16 sha256 :: Either String (Digest SHA256)
  let hash = HashAlgo_SHA256 :=> digest
      outputPath = makeFixedOutputPath storeDir ContentAddressMethod_Flat hash mempty (bad fileName)
  pure
    ( ContextDerivation
        { contextDerivationName = bad fileName
        , contextDerivationOutputs = DerivationType_Fixed :=> Map.singleton out FixedDerivationOutput
            { fMethod = ContentAddressMethod_Flat
            , fHash = hash
            }
        , contextDerivationPlatform = "builtin"
        , contextDerivationBuilder = "builtin:fetchurl"
        , contextDerivationArgs = mempty
        , contextDerivationEnv = Map.fromList
            [ ("name", textWithoutContext fileName)
            -- The derivation's own output, which isn't an input.
            , ("out", textWithoutContext (storePathToText storeDir outputPath))
            , ("url", textWithoutContext url)
            , ("urls", textWithoutContext url)
            , ("outputHash", textWithoutContext sha256)
            , ("outputHashAlgo", "sha256")
            , ("outputHashMode", "flat")
            , ("preferLocalBuild", "1")
            , ("system", "builtin")
            ]
        }
    , outputPath
    )

-- | The variables that 'unpackSourceBuilder' reads.
unpackSourceEnvironment
  :: ContextText
  -> Maybe ContextText
  -- ^ The @.cabal@ file from the package index, when it is a later
  -- revision than the one in the tarball.
  -> [(Text, ContextText)]
unpackSourceEnvironment tarball cabalFile =
  [ ("tarball", tarball)
  , ("cabalFile", maybe "" id cabalFile)
  ]

-- | Unpack a source tarball to @$out@, without the directory that
-- holds its files.
unpackSourceBuilder :: IO ()
unpackSourceBuilder = do
  tarball <- getEnv "tarball"
  cabalFile <- getEnv "cabalFile"
  outputPath <- getEnv "out"
  buildTop <- getEnv "NIX_BUILD_TOP"
  let unpacked = buildTop </> "unpacked"
  createDirectory unpacked
  Tar.unpack unpacked . Tar.read . GZip.decompress =<< LBS.readFile tarball
  entries <- listDirectory unpacked
  packageDirectory <- case entries of
    [one] -> pure (unpacked </> one)
    found -> fail $ "expected one directory in " <> tarball <> ", found: " <> show found
  when (not (null cabalFile)) $ do
    files <- listDirectory packageDirectory
    forM_ (filter (".cabal" `List.isSuffixOf`) files) $ \file ->
      copyFile cabalFile (packageDirectory </> file)
  callProcess "cp" ["-r", "--no-preserve=mode", packageDirectory, outputPath]
