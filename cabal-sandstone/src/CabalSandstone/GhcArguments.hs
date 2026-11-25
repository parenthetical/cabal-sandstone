-- | The arguments of the @ghc --make@ call that Cabal makes for a
-- component, turned into what compiling its modules one at a time
-- needs.
module CabalSandstone.GhcArguments
  ( dropParallelFlags
  , outputDirectoryOf
  , remapMakefile
  , PackageImport (..)
  , splitPackageImports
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
                  hasExtension extensions = any (`T.isSuffixOf` prerequisite) extensions
                  -- A literate source counts as the module's source too.
                  -- Its real path is in the returned map.
                  sourceExtension
                    | hasExtension [".hs-boot", ".lhs-boot"] = Just "hs-boot"
                    | hasExtension [".hs", ".lhs"] = Just "hs"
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

-- | An import of a module of a dependency whose interfaces are under
-- 'dependencyDirectory'.
data PackageImport = PackageImport
  { importingObject :: Text
  -- ^ The makefile target of the importing module.
  , importedUnit :: Text
  , importedModulePath :: Text
  } deriving (Eq, Show)

-- | Drop the interface lines of other packages from a
-- @ghc -M -include-pkg-deps@ makefile, returning those under
-- @sandstone-dependencies@ as imports.
splitPackageImports :: Text -> (Text, [PackageImport])
splitPackageImports rawMakefile =
  let (keptLines, imports) = foldr step ([], []) (T.lines rawMakefile)
  in (T.unlines keptLines, imports)
  where
    marker = "sandstone-dependencies/"
    isInterface path = any (`T.isSuffixOf` path) [".hi", ".dyn_hi", ".hi-boot", ".dyn_hi-boot"]
    step line (keptLines, imports) =
      let (target, rest) = T.breakOn " : " line
      in case T.stripPrefix " : " rest of
        Just prerequisite
          | isInterface prerequisite
          , (_, afterMarker) <- T.breakOn marker prerequisite
          , Just unitAndPath <- T.stripPrefix marker afterMarker
          , (unit, afterUnit) <- T.breakOn "/interfaces/" unitAndPath
          , Just interfaceFile <- T.stripPrefix "/interfaces/" afterUnit ->
              (keptLines, PackageImport target unit (fst (T.breakOn "." interfaceFile)) : imports)
          | isInterface prerequisite && "/" `T.isPrefixOf` prerequisite -> (keptLines, imports)
        _ -> (line : keptLines, imports)
