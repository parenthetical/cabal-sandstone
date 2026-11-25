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
  , IncludedFilesByModule
  ) where

import Data.Char (isDigit)
import Data.List qualified as List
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

-- | The files of the package that CPP includes into a module, such as
-- headers or other Haskell sources, by module path and source
-- extension. Paths are relative to the package directory.
type IncludedFilesByModule = Map (FilePath, Text) [FilePath]

-- | Rewrite the makefile of @ghc -M -include-cpp-deps@ so that every
-- path is a module path. The makefile's objects and interfaces carry the
-- @-odir@ prefix and its sources carry their source directory. Included
-- files outside the package or under @dist@ are dropped, and the rest are
-- returned per module.
remapMakefile :: Text -> Text -> (Text, SourceFileByModule, IncludedFilesByModule)
remapMakefile outputDirectory rawMakefile =
  let (reversedLines, sourceFiles, includedFiles) = List.foldl' step ([], Map.empty, Map.empty) (T.lines rawMakefile)
  in (T.unlines (reverse reversedLines), sourceFiles, Map.map reverse includedFiles)
  where
    outputPrefix = outputDirectory <> "/"
    withoutOutputPrefix path = fromMaybe path $ T.stripPrefix outputPrefix path
    isInterface path = any (`T.isSuffixOf` path) [".hi", ".hi-boot", ".dyn_hi", ".dyn_hi-boot"]
    -- ghc -M writes a module's own source before the files that CPP
    -- includes into it. The source of a main module can have any name.
    step accumulated@(reversedLines, sourceFiles, includedFiles) line
      | "#" `T.isPrefixOf` line || T.null line = (line : reversedLines, sourceFiles, includedFiles)
      | otherwise =
          let (rawTarget, rest) = T.breakOn " : " line
          in case T.stripPrefix " : " rest of
            Nothing -> (line : reversedLines, sourceFiles, includedFiles)
            Just prerequisite
              | isInterface prerequisite ->
                  ((target <> " : " <> withoutOutputPrefix prerequisite) : reversedLines, sourceFiles, includedFiles)
              | isHaskellSource && not (Map.member moduleKey sourceFiles) ->
                  ( (target <> " : " <> modulePath <> "." <> sourceExtension) : reversedLines
                  , Map.insert moduleKey (T.unpack prerequisite) sourceFiles
                  , includedFiles
                  )
              | "/" `T.isPrefixOf` prerequisite || "dist/" `T.isPrefixOf` prerequisite -> accumulated
              | otherwise ->
                  (reversedLines, sourceFiles, Map.insertWith (<>) moduleKey [T.unpack prerequisite] includedFiles)
              where
                target = withoutOutputPrefix rawTarget
                (modulePath, targetExtension) = T.breakOn "." target
                sourceExtension = if targetExtension == ".o-boot" then "hs-boot" else "hs"
                moduleKey = (T.unpack modulePath, sourceExtension)
                -- A literate source counts as the module's source too.
                -- Its real path is in the returned map.
                isHaskellSource = any (`T.isSuffixOf` prerequisite) $ case sourceExtension of
                  "hs-boot" -> [".hs-boot", ".lhs-boot"]
                  _ -> [".hs", ".lhs"]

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
