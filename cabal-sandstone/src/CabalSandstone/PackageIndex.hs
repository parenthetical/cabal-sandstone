-- | The packages that cabal's solver can choose from, read from an
-- @all-cabal-hashes@ archive: for every version of every package on
-- Hackage, its @.cabal@ file and the hash of its source tarball.
--
-- A derivation turns the archive into two files that the planner reads
-- without loading every @.cabal@ file: the files' contents one after
-- the other, and a line for each with where it is.
module CabalSandstone.PackageIndex
  ( packageIndexBuilder
  , PackageIndex (..)
  , readPackageIndex
  , hackageTarballUrl
  ) where

import Codec.Archive.Tar qualified as Tar
import Codec.Compression.GZip qualified as GZip
import Control.Monad (forM)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.ByteString.Lazy qualified as LBS
import Data.IORef
import Data.List qualified as List
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Either (rights)
import Distribution.Client.HashValue (HashValue, hashFromTUF)
import Distribution.Client.IndexUtils (parsePreferredVersionsWarnings)
import Distribution.Types.Dependency (Dependency (..))
import Distribution.Version (intersectVersionRanges)
import Distribution.Client.Types.PackageLocation (PackageLocation (RepoTarballPackage), UnresolvedSourcePackage)
import Distribution.Client.Types.Repo (Repo (..), emptyRemoteRepo)
import Distribution.Client.Types.RepoName (RepoName (..))
import Distribution.Client.Types.SourcePackageDb (SourcePackageDb (..))
import Distribution.Package (PackageId, PackageIdentifier (..), mkPackageName)
import Distribution.PackageDescription.Parsec (parseGenericPackageDescriptionMaybe)
import Distribution.Pretty (prettyShow)
import Distribution.Solver.Types.PackageIndex qualified as SolverIndex
import Distribution.Solver.Types.SourcePackage (SourcePackage (..))
import Distribution.Text (simpleParse)
import Hackage.Security.Client qualified as Security
import System.Directory (createDirectory)
import System.Environment (getEnv)
import System.FilePath (splitDirectories, takeExtension, (</>))
import System.IO
import System.IO.Unsafe (unsafeInterleaveIO)

cabalFilesName, entriesName, preferredVersionsName :: FilePath
cabalFilesName = "cabal-files"
entriesName = "entries"
preferredVersionsName = "preferred-versions"

-- | Where a package version's @.cabal@ file is in 'cabalFilesName'.
data CabalFileLocation = CabalFileLocation
  { packageName :: String
  , packageVersion :: String
  , offset :: Integer
  , size :: Int
  }

packageIndexBuilder :: IO ()
packageIndexBuilder = do
  archive <- getEnv "allCabalHashes"
  outputPath <- getEnv "out"
  createDirectory outputPath
  pendingCabalFile <- newIORef Nothing
  bytesWritten <- newIORef (0 :: Integer)
  withBinaryFile (outputPath </> cabalFilesName) WriteMode $ \cabalFiles ->
    withFile (outputPath </> entriesName) WriteMode $ \entries ->
     withBinaryFile (outputPath </> preferredVersionsName) WriteMode $ \preferredVersions -> do
      let visit entry = case (Tar.entryContent entry, drop 1 (splitDirectories (Tar.entryPath entry))) of
            (Tar.NormalFile contents _, [_, file])
              | file == "preferred-versions" -> do
                  LBS.hPut preferredVersions contents
                  LBS.hPut preferredVersions "\n"
            (Tar.NormalFile contents _, [name, version, file])
              | takeExtension file == ".cabal" -> do
                  position <- readIORef bytesWritten
                  let strictContents = LBS.toStrict contents
                  BS.hPut cabalFiles strictContents
                  writeIORef bytesWritten (position + fromIntegral (BS.length strictContents))
                  writeIORef pendingCabalFile $
                    Just (CabalFileLocation name version position (BS.length strictContents))
              -- The archive has a version's @.json@ file right after
              -- its @.cabal@ file.
              | takeExtension file == ".json" -> do
                  pending <- readIORef pendingCabalFile
                  case (pending, tarballSha256 (LBS.toStrict contents)) of
                    (Just location, Just sha256)
                      | packageName location == name && packageVersion location == version ->
                          hPutStrLn entries $ List.intercalate "\t"
                            [name, version, show (offset location), show (size location), BS8.unpack sha256]
                    _ -> pure ()
            _ -> pure ()
          failed problem = fail $ "could not read " <> archive <> ": " <> show problem
      Tar.foldEntries (\entry rest -> visit entry >> rest) (pure ()) failed . Tar.read . GZip.decompress
        =<< LBS.readFile archive

-- | The value of the @SHA256@ field of a @.json@ file of the archive.
tarballSha256 :: BS.ByteString -> Maybe BS.ByteString
tarballSha256 json =
  let marker = "\"SHA256\":\""
      (_, afterMarker) = BS.breakSubstring marker json
      digest = BS8.takeWhile (/= '"') (BS.drop (BS.length marker) afterMarker)
  in if BS.null afterMarker || BS.null digest then Nothing else Just digest

data PackageIndex = PackageIndex
  { sourcePackages :: SourcePackageDb
  , sourceHashes :: Map PackageId HashValue
  -- ^ The hash of each version's source tarball.
  }

hackageTarballUrl :: PackageId -> String
hackageTarballUrl packageId =
  "https://hackage.haskell.org/package/" <> prettyShow packageId <> "/" <> prettyShow packageId <> ".tar.gz"

-- | Read the output of the index derivation. A @.cabal@ file is read
-- and parsed when the solver looks at that version.
readPackageIndex :: FilePath -> IO PackageIndex
readPackageIndex directory = do
  entryLines <- lines <$> readFile (directory </> entriesName)
  versions <- fmap concat $ forM entryLines $ \line -> case splitOn '\t' line of
    [name, versionText, offsetText, sizeText, sha256]
      | Just version <- simpleParse versionText -> do
          let packageId = PackageIdentifier (mkPackageName name) version
          cabalFile <- unsafeInterleaveIO $
            withBinaryFile (directory </> cabalFilesName) ReadMode $ \cabalFiles -> do
              hSeek cabalFiles AbsoluteSeek (read offsetText)
              BS.hGet cabalFiles (read sizeText)
          description <- unsafeInterleaveIO $ do
            contents <- pure cabalFile
            case parseGenericPackageDescriptionMaybe contents of
              Just parsed -> pure parsed
              Nothing -> fail $ "could not parse the .cabal file of " <> prettyShow packageId <> " in the package index"
          pure
            [ ( SourcePackage
                  { srcpkgPackageId = packageId
                  , srcpkgDescription = description
                  , srcpkgSource = RepoTarballPackage hackage packageId Nothing
                  -- The archive has the latest revision of the file,
                  -- which replaces the one in the tarball.
                  , srcpkgDescrOverride = Just (LBS.fromStrict cabalFile)
                  }
              , (packageId, hashFromTUF (Security.Hash sha256))
              )
            ]
    _ -> pure []
  -- The versions of a package that its maintainers have not deprecated.
  -- The solver prefers them.
  preferences <-
    Map.fromListWith intersectVersionRanges
      . map (\(Dependency name range _) -> (name, range))
      . rights
      . parsePreferredVersionsWarnings
      <$> LBS.readFile (directory </> preferredVersionsName)
  pure PackageIndex
    { sourcePackages = SourcePackageDb
        { packageIndex = SolverIndex.fromList (map fst versions :: [UnresolvedSourcePackage])
        , packagePreferences = preferences
        }
    , sourceHashes = Map.fromList (map snd versions)
    }
  where
    hackage = RepoRemote (emptyRemoteRepo (RepoName "hackage.haskell.org")) "/package-index-is-not-on-disk"
    splitOn separator text = case break (== separator) text of
      (field, []) -> [field]
      (field, _ : rest) -> field : splitOn separator rest
