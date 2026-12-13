module PackageDirectory (packageCabalFileName) where

import Data.List (isSuffixOf)
import Language.Haskell.TH (Exp, Q, litE, location, loc_filename, runIO, stringL)
import System.Directory (canonicalizePath, listDirectory)
import System.FilePath (takeDirectory)

-- | Searches up from the splice's canonicalized source path, like
-- file-embed's makeRelativeToProject.
packageCabalFileName :: Q Exp
packageCabalFileName = do
  sourcePath <- loc_filename <$> location
  canonicalSourcePath <- runIO (canonicalizePath sourcePath)
  let findCabalFile directory = do
        entries <- listDirectory directory
        case filter (".cabal" `isSuffixOf`) entries of
          cabalFile : _ -> pure cabalFile
          []
            | takeDirectory directory == directory ->
                fail ("no .cabal file in a parent directory of " <> canonicalSourcePath)
            | otherwise -> findCabalFile (takeDirectory directory)
  litE . stringL =<< runIO (findCabalFile (takeDirectory canonicalSourcePath))
