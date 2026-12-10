-- | A package's source as the builders get it. A local package's files
-- are store objects of their own, so an edit adds one file to the store
-- instead of a copy of the package.
module CabalSandstone.SourceFiles
  ( PackageSourceInput (..)
  , packageSourceEnvironment
  , readPackageSourceInput
  , copyPackageSource
  , copySourceFiles
  , LocalPackageSource (..)
  , insertSourceFiles
  , packageSourcesEnvironment
  , readPackageSources
  ) where

import Control.Monad (forM_)
import Control.Monad.IO.Class (MonadIO, liftIO)
import Data.Traversable (for)
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import System.Directory (canonicalizePath, createDirectoryIfMissing)
import System.Environment (lookupEnv)
import System.FilePath (normalise, takeDirectory, takeFileName, (</>))
import System.Process (callProcess)
import Sandstone.StringContext (ContextText, contextText, textWithoutContext)

import System.Nix.StorePath (StorePath, storePathToText)
import Sandstone.CompileModules (storeNameify)
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..))

import CabalSandstone.Derivations (argumentLines, fromArgumentLines)
import CabalSandstone.Tools (parseStorePath, pathInStoreText, renderStorePath)

-- | The source of a unit's package.
data PackageSourceInput
  = -- | A directory in the store, such as an unpacked tarball.
    SourceDirectory ContextText
  | -- | Each file by its path in the package.
    SourceFiles [(FilePath, StorePath)]

-- | A list of files goes through @passAsFile@, since it can be too long
-- for a variable. This sets @passAsFile@ to that one variable, so the rest
-- of the derivation can't use it.
packageSourceEnvironment :: Text -> PackageSourceInput -> [(Text, ContextText)]
packageSourceEnvironment name = \case
  SourceDirectory directory -> [(name, directory)]
  SourceFiles files ->
    [ (filesVariable name, sourceFileLines files)
    , ("passAsFile", textWithoutContext (filesVariable name))
    ]

filesVariable :: Text -> Text
filesVariable name = name <> "Files"

sourceFileLines :: [(FilePath, StorePath)] -> ContextText
sourceFileLines files =
  argumentLines [textWithoutContext (T.pack path <> "\t") <> renderStorePath file | (path, file) <- files]

parseSourceFileLine :: Text -> Either String (FilePath, StorePath)
parseSourceFileLine line = case T.splitOn "\t" line of
  [path, file] -> (,) (T.unpack path) <$> parseStorePath file
  _ -> Left $ "not a source file: " <> T.unpack line

-- | The source that 'packageSourceEnvironment' gave the builder under the
-- given name.
readPackageSourceInput :: Text -> IO PackageSourceInput
readPackageSourceInput name = do
  directory <- lookupEnv (T.unpack name)
  fileListPath <- lookupEnv (T.unpack (filesVariable name) <> "Path")
  case (directory, fileListPath) of
    (Just sourceDirectory, _) -> SourceDirectory <$> either fail pure (pathInStoreText (T.pack sourceDirectory))
    (Nothing, Just listFile) ->
      SourceFiles <$> (either fail pure . traverse parseSourceFileLine . fromArgumentLines =<< T.readFile listFile)
    (Nothing, Nothing) -> fail $ "the builder has neither " <> T.unpack name <> " nor its files"

-- | Copy a source to a new directory, with writable files.
copyPackageSource :: PackageSourceInput -> FilePath -> IO ()
copyPackageSource source destination = case source of
  SourceDirectory directory ->
    callProcess "cp" ["-r", "--no-preserve=mode", T.unpack (contextText directory), destination]
  SourceFiles files -> copySourceFiles files destination

copySourceFiles :: [(FilePath, StorePath)] -> FilePath -> IO ()
copySourceFiles files destination = do
  createDirectoryIfMissing True destination
  forM_ files $ \(path, file) -> do
    createDirectoryIfMissing True (takeDirectory (destination </> path))
    callProcess "cp" ["--no-preserve=mode", T.unpack (storePathToText storeDir file), destination </> path]

-- | What the project derivation gets for a local package, by the
-- package's directory relative to the project, or for a tarball that
-- cabal made or fetched, by its path.
data LocalPackageSource
  = LocalPackageFiles [(FilePath, StorePath)]
  | LocalPackageTarball StorePath

-- | Add each of a directory's listed files to the store as an object of
-- its own, named after the file, so a compile derivation that adds a
-- module's file gets the same object. A symlink's target is added, as
-- copying the file would.
insertSourceFiles :: MonadIO m => StoreOperations m -> FilePath -> [FilePath] -> m [(FilePath, StorePath)]
insertSourceFiles storeOperations directory files =
  for files $ \file -> do
    resolved <- liftIO $ canonicalizePath (directory </> file)
    inserted <- insertFileFromPath storeOperations resolved (sourceObjectName (takeFileName file))
    either (\invalid -> liftIO (fail ("can't add " <> file <> " to the store: " <> show invalid))) (\path -> pure (normalise file, path)) inserted

-- | Nix reads a store path ending in @.drv@ as a derivation, so such a
-- file's name gets a @-file@ suffix.
sourceObjectName :: FilePath -> Text
sourceObjectName fileName
  | ".drv" `T.isSuffixOf` name = name <> "-file"
  | otherwise = name
  where
    name = storeNameify (T.pack fileName)

-- | The project derivation's variable with the local packages' sources,
-- passed as a file, since it lists every file of every package.
packageSourcesEnvironment :: [(FilePath, LocalPackageSource)] -> [(Text, ContextText)]
packageSourcesEnvironment sources =
  [ ( "packageSources"
    , argumentLines $ concat
        [ case source of
            LocalPackageFiles files ->
              [ textWithoutContext ("files\t" <> T.pack key <> "\t" <> T.pack path <> "\t") <> renderStorePath file
              | (path, file) <- files
              ]
            LocalPackageTarball tarball ->
              [textWithoutContext ("tarball\t" <> T.pack key <> "\t") <> renderStorePath tarball]
        | (key, source) <- sources
        ]
    )
  , ("passAsFile", "packageSources")
  ]

-- | The sources that 'packageSourcesEnvironment' gave the builder.
readPackageSources :: IO (Map FilePath LocalPackageSource)
readPackageSources = do
  listFile <- maybe (fail "the builder doesn't have packageSourcesPath") pure =<< lookupEnv "packageSourcesPath"
  entries <- either fail pure . traverse parseLine . fromArgumentLines =<< T.readFile listFile
  let filesByPackage = Map.map reverse $ Map.fromListWith (<>) [(key, [file]) | Left (key, file) <- entries]
      tarballs = Map.fromList [(key, LocalPackageTarball tarball) | Right (key, tarball) <- entries]
  pure (Map.map LocalPackageFiles filesByPackage <> tarballs)
  where
    parseLine line = case T.splitOn "\t" line of
      ["files", key, path, file] -> (\storePath -> Left (T.unpack key, (T.unpack path, storePath))) <$> parseStorePath file
      ["tarball", key, tarball] -> (\storePath -> Right (T.unpack key, storePath)) <$> parseStorePath tarball
      _ -> Left $ "not a package source: " <> T.unpack line
