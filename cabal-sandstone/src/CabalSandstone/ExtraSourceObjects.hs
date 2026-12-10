-- | The index of a unit's extra-source objects: a line per object with its
-- path in the package directory and its file in the store, separated by a
-- tab.
module CabalSandstone.ExtraSourceObjects
  ( extraSourceObjectsScript
  , readExtraSourceObjects
  ) where

import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Traversable (for)

-- | The script that writes the index to @$out@. Its arguments are pairs
-- of an object's path and the output that has the object at that path.
extraSourceObjectsScript :: [Text]
extraSourceObjectsScript =
  [ "set -eu"
  , ": > \"$out\""
  , "while [ $# -gt 0 ]; do printf '%s\\t%s\\n' \"$1\" \"$2/$1\" >> \"$out\"; shift 2; done"
  ]

readExtraSourceObjects :: FilePath -> IO [(FilePath, FilePath)]
readExtraSourceObjects indexFile = do
  contents <- T.readFile indexFile
  for (T.lines contents) $ \line -> case T.splitOn "\t" line of
    [objectPath, objectFile] -> pure (T.unpack objectPath, T.unpack objectFile)
    _ -> fail $ indexFile <> ": not a line of an extra-source objects index: " <> T.unpack line
