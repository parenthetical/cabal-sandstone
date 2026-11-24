-- | The @cabal sandstone@ command. It adds the package's source to the
-- store, writes the package plan derivation, and runs @nix build@ on the
-- output of the derivation that the plan writes.
module CabalSandstone.Build
  ( buildCommand
  ) where

import Control.Monad (forM_)
import Data.Dependent.Sum (DSum (..))
import Data.List qualified as List
import Data.Map qualified as Map
import Data.Some (Some (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Vector qualified as V
import Distribution.Package (packageId)
import Distribution.Pretty (prettyShow)
import Distribution.Simple.PackageDescription (readGenericPackageDescription)
import Distribution.Verbosity qualified as Verbosity
import System.Directory
import System.Environment (getExecutablePath)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Nix.ContentAddress
import System.Nix.Derivation
import System.Nix.DerivedPath
import System.Nix.Hash
import System.Nix.OutputName
import System.Nix.Placeholder
import System.Nix.StorePath
import System.Process hiding (env)

import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, out)

import CabalSandstone.PackagePlan (packagePlanEnvironment)
import CabalSandstone.Tools

data BuildOptions = BuildOptions
  { ghcDerivingPath :: Maybe Text
  , daemonSocket :: FilePath
  , nixStore :: Maybe String
  , outLink :: Maybe FilePath
  , packageDirectory :: FilePath
  }

defaultBuildOptions :: BuildOptions
defaultBuildOptions = BuildOptions
  { ghcDerivingPath = Nothing
  , daemonSocket = "/nix/var/nix/daemon-socket/socket"
  , nixStore = Nothing
  , outLink = Just "result"
  , packageDirectory = "."
  }

usage :: String
usage = unlines
  [ "Usage: cabal sandstone --ghc DERIVING_PATH [OPTIONS] [PACKAGE_DIRECTORY]"
  , ""
  , "  --ghc DERIVING_PATH    ghc as a store path or as DERIVATION^OUTPUT"
  , "  --daemon-socket PATH   the socket of the Nix daemon to add derivations through"
  , "  --store URL            the store that nix builds in, when it is not the default"
  , "  --out-link PATH        where to link the result (default: result)"
  , "  --no-link              do not link the result"
  ]

parseBuildOptions :: [String] -> Either String BuildOptions
parseBuildOptions = go defaultBuildOptions
  where
    go options = \case
      [] -> Right options
      "--ghc" : value : rest -> go options{ghcDerivingPath = Just (T.pack value)} rest
      "--daemon-socket" : value : rest -> go options{daemonSocket = value} rest
      "--store" : value : rest -> go options{nixStore = Just value} rest
      "--out-link" : value : rest -> go options{outLink = Just value} rest
      "--no-link" : rest -> go options{outLink = Nothing} rest
      flag@('-' : _) : _ -> Left $ "unknown option: " <> flag
      directory : rest -> go options{packageDirectory = directory} rest

-- | A deriving path as the Nix command line writes it, with @^@
-- between a derivation and its output.
parseDerivingPath :: Text -> Either String SingleDerivedPath
parseDerivingPath text =
  either (\invalid -> Left $ "not a deriving path: " <> T.unpack text <> ": " <> show invalid) Right $
    parseSingleDerivedPath storeDir (T.replace "^" "!" text)

storePathContaining :: FilePath -> Either String StorePath
storePathContaining file =
  case T.splitOn "/" (T.pack file) of
    "" : "nix" : "store" : object : _ -> parseStorePath ("/nix/store/" <> object)
    _ -> Left $ file <> " is not in the Nix store"

sourceExclusions :: [FilePath]
sourceExclusions = ["dist", "dist-newstyle", ".git", "result"]

buildCommand :: [String] -> IO ()
buildCommand arguments = do
  options <- case parseBuildOptions arguments of
    Left problem -> hPutStrLn stderr problem >> hPutStrLn stderr usage >> exitFailure
    Right options -> pure options
  ghc <- case ghcDerivingPath options of
    Nothing -> hPutStrLn stderr usage >> exitFailure
    Just text -> either fail pure $ parseDerivingPath text
  tools <- toolsFromEnvironment $ \name -> "CABAL_SANDSTONE_" <> map toUpperAscii name

  executable <- getExecutablePath
  executableStorePath <- case storePathContaining executable of
    Left problem -> fail $ "cabal-sandstone runs as the builder of derivations, so it must be installed in the Nix store: " <> problem
    Right path -> pure path

  entries <- listDirectory (packageDirectory options)
  cabalFile <- case filter (".cabal" `List.isSuffixOf`) entries of
    [one] -> pure one
    found -> fail $ "expected one .cabal file in " <> packageDirectory options <> ", found: " <> show found
  description <- readGenericPackageDescription Verbosity.silent (packageDirectory options </> cabalFile)
  let installName = T.pack $ prettyShow $ packageId description

  planDrv <- withSystemTempDirectory "cabal-sandstone-source" $ \temporary -> do
    let sourceCopy = temporary </> "source"
    createDirectory sourceCopy
    forM_ (filter (`notElem` sourceExclusions) entries) $ \entry ->
      callProcess "cp" ["-r", "--no-preserve=mode", packageDirectory options </> entry, sourceCopy </> entry]

    added <- runStoreRpc (daemonSocket options) $ do
      Right source <- insertFileFromPath declaredStoreOps sourceCopy (installName <> "-source")
      let ghcText = pathOrPlaceholderFromSingleDerivedPath storeDir ghc
          opaque = SingleDerivedPath_Opaque
      Right planDrv <- insertDerivation declaredStoreOps $ Derivation
        { name = bad $ installName <> ".drv"
        , outputs = DerivationType_ContentAddressing :=> Map.singleton out ContentAddressedDerivationOutput
            { caMethod = ContentAddressMethod_Text
            , caHashAlgo = Some HashAlgo_SHA256
            }
        , inputs = foldMap derivationInputsFromSingleDerivedPath
            [ opaque source
            , ghc
            , opaque executableStorePath
            , opaque (bash tools)
            , opaque (coreutils tools)
            , opaque (lndir tools)
            ]
        , platform = "x86_64-linux"
        , builder = T.pack executable
        , args = V.fromList ["builder", "package-plan"]
        , env = Map.fromList $
            [ ("name", installName <> ".drv")
            , ("system", "x86_64-linux")
            , ("PATH", renderStorePath (coreutils tools) <> "/bin")
            , ("LANG", "C.UTF-8")
            , ("requiredSystemFeatures", "builder-rpc-v0")
            ]
            <> packagePlanEnvironment ghcText source
            <> toolEnvironment tools
        }
      pure planDrv
    either (fail . show) pure added

  let installable = renderStorePath planDrv <> "^out^out"
      linkArguments = maybe ["--no-link"] (\link -> ["--out-link", link]) (outLink options)
      storeArguments = maybe [] (\store -> ["--store", store]) (nixStore options)
  T.hPutStrLn stderr $ "building " <> installable
  callProcess "nix" $
    ["--extra-experimental-features", "nix-command ca-derivations dynamic-derivations"]
      <> storeArguments
      <> ["build", "-L", "--print-out-paths", T.unpack installable]
      <> linkArguments
  where
    toUpperAscii character
      | character >= 'a' && character <= 'z' = toEnum (fromEnum character - 32)
      | otherwise = character
