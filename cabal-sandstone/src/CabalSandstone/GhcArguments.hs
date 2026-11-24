-- | The arguments of the @ghc --make@ call that Cabal makes for a
-- component, turned into what compiling its modules one at a time
-- needs.
module CabalSandstone.GhcArguments
  ( dropParallelFlags
  , outputDirectoryOf
  , remapMakefile
  , SourceFileByModule
  ) where

import Data.Char (isDigit)
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

-- | One-shot ghc ignores @-j@, and RTS options vary with the building
-- machine's core count, which would give two machines different
-- derivations for the same module.
dropParallelFlags :: [Text] -> [Text]
dropParallelFlags = go
  where
    go ("+RTS" : rest) = go $ drop 1 $ dropWhile (/= "-RTS") rest
    go (flag : rest) | "-j" `T.isPrefixOf` flag && T.all isDigit (T.drop 2 flag) = go rest
    go (flag : rest) = flag : go rest
    go [] = []

outputDirectoryOf :: [Text] -> Text
outputDirectoryOf ("-odir" : directory : _) = directory
outputDirectoryOf (_ : rest) = outputDirectoryOf rest
outputDirectoryOf [] = "dist/build"

-- | The real source file of a module, by module path and source
-- extension.
type SourceFileByModule = Map (FilePath, Text) FilePath

-- | Rewrite the makefile of @ghc -M@ so that every path is a module
-- path. The makefile's objects and interfaces carry the @-odir@
-- prefix and its sources carry their source directory.
remapMakefile :: Text -> Text -> (Text, SourceFileByModule)
remapMakefile outputDirectory rawMakefile =
  let (rewrittenLines, sourceFiles) = foldr step ([], Map.empty) (T.lines rawMakefile)
  in (T.unlines rewrittenLines, sourceFiles)
  where
    outputPrefix = outputDirectory <> "/"
    withoutOutputPrefix path = fromMaybe path $ T.stripPrefix outputPrefix path
    step line (rewrittenLines, sourceFiles)
      | "#" `T.isPrefixOf` line || T.null line = (line : rewrittenLines, sourceFiles)
      | otherwise =
          let (rawTarget, rest) = T.breakOn " : " line
          in case T.stripPrefix " : " rest of
            Nothing -> (line : rewrittenLines, sourceFiles)
            Just prerequisite ->
              let target = withoutOutputPrefix rawTarget
                  (modulePath, _) = T.breakOn "." target
                  sourceExtension
                    | ".hs-boot" `T.isSuffixOf` prerequisite = Just "hs-boot"
                    | ".hs" `T.isSuffixOf` prerequisite = Just "hs"
                    | otherwise = Nothing
              in case sourceExtension of
                Just extension ->
                  ( (target <> " : " <> modulePath <> "." <> extension) : rewrittenLines
                  , Map.insert (T.unpack modulePath, extension) (T.unpack prerequisite) sourceFiles
                  )
                Nothing ->
                  ( (target <> " : " <> withoutOutputPrefix prerequisite) : rewrittenLines
                  , sourceFiles
                  )
