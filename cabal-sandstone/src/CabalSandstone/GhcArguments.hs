{-# LANGUAGE PatternSynonyms #-}
-- | Cabal's @ghc --make@ calls for a component, as the fork records them,
-- turned into what compiling its modules one at a time needs.
module CabalSandstone.GhcArguments
  ( dependencyCall
  , moduleCall
  , moduleGraphArguments
  , callRunsImportedCode
  , namesPlugin
  , outputDirectoryOf
  , packageIncludeDirectories
  , moduleCompileCall
  , callArguments
  , remapMakefile
  , PackageImport (..)
  , splitPackageImports
  , SourceFileByModule
  , IncludedFilesByModule
  ) where

import Data.List qualified as List
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Distribution.Simple.Flag (flagToList, fromFlagOrDefault, pattern Flag, pattern NoFlag)
import Distribution.Simple.Program.GHC
import Distribution.Simple.Program.Types (ConfiguredProgram (..))
import Distribution.Utils.NubList (fromNubListR)
import Distribution.Utils.Path (getSymbolicPath)
import Language.Haskell.Extension (Extension (..), KnownExtension (..))
import Sandstone.StringContext (ContextText, textWithoutContext)

import Sandstone.CompileModules (ModuleCompileCall (..), OutputSuffixes (..))

import CabalSandstone.Tools (pathWithStoreContext)

-- | The call for @ghc -M@, with the inputs of Cabal's call. Its mode and
-- job count would make @ghc -M@ fail or vary with the machine.
dependencyCall :: GhcCall -> GhcCall
dependencyCall = overOptions $ \options -> options
  { ghcOptMode = NoFlag
  , ghcOptNoLink = NoFlag
  , ghcOptNumJobs = NoFlag
  }

-- | The call for @ghc -c@ on one module, without Cabal's inputs: the
-- compile derivation names the module's source.
moduleCall :: GhcCall -> GhcCall
moduleCall = overOptions (\options -> options
  { ghcOptInputFiles = mempty
  , ghcOptInputScripts = mempty
  , ghcOptInputModules = mempty
  -- The data for a module's own recompilation check changes with every
  -- edit of its source, and importers don't read it.
  , ghcOptExtra = ghcOptExtra options <> ["-fno-write-if-self-recomp"]
  }) . dependencyCall

overOptions :: (GhcOptions -> GhcOptions) -> GhcCall -> GhcCall
overOptions change call = call {ghcCallOptions = change (ghcCallOptions call)}

-- | The arguments of @ghc -M@ for the call. ghc loads the plugins named on
-- its command line before anything else, and reads their interfaces,
-- which planned dependencies don't have yet. The plugins don't change the
-- module graph, and @-fclear-plugins@ goes last to clear those of the
-- program's arguments too.
moduleGraphArguments :: GhcCall -> [String]
moduleGraphArguments call = ghcCallArguments (dependencyCall call) <> ["-fclear-plugins"]

-- | Whether the call makes every module run code at compile time: it turns
-- on an extension with splices or names a plugin, in the component's
-- extensions, its @ghc-options@ or the project's.
callRunsImportedCode :: GhcCall -> Bool
callRunsImportedCode call =
  any (`elem` map EnableExtension [TemplateHaskell, QuasiQuotes]) (fromNubListR (ghcOptExtensions options))
    || any (`elem` ["-XTemplateHaskell", "-XQuasiQuotes"]) extraArguments
    || namesPlugin extraArguments
  where
    options = ghcCallOptions call
    program = ghcCallProgram call
    extraArguments = ghcOptExtra options <> map T.pack (programDefaultArgs program <> programOverrideArgs program)

-- | Whether GHC arguments load a plugin, with @-fplugin=M@ or @-fplugin M@.
-- This also counts a plugin that a later @-fclear-plugins@ drops, since an
-- extra one only makes modules wait for their dependencies' objects.
namesPlugin :: [Text] -> Bool
namesPlugin = any (\argument -> argument == "-fplugin" || "-fplugin=" `T.isPrefixOf` argument)

-- | The directory of the objects and interfaces, which Cabal always gives.
outputDirectoryOf :: GhcCall -> Either String Text
outputDirectoryOf call = case ghcOptObjDir (ghcCallOptions call) of
  Flag directory -> Right (T.pack (getSymbolicPath directory))
  NoFlag -> Left "Cabal's ghc call doesn't name an object directory"

-- | The call's CPP include directories in the package, not in the build
-- directory. Cabal passes the package's own directory as @.@.
packageIncludeDirectories :: GhcCall -> [FilePath]
packageIncludeDirectories call =
  [ directory
  | directory <- map getSymbolicPath (fromNubListR (ghcOptCppIncludePath (ghcCallOptions call)))
  , not (null directory)
  , not ("/" `List.isPrefixOf` directory)
  , not ("dist" `List.isPrefixOf` directory)
  ]

moduleCompileCall :: GhcCall -> ModuleCompileCall
moduleCompileCall call = ModuleCompileCall
  { moduleCompileFlags = callArguments call
  , moduleCompileOutputs = callOutputs (ghcCallOptions call)
  }

-- | The object and interface suffixes of each way that a call compiles,
-- with GHC's defaults for the suffixes that Cabal leaves out.
callOutputs :: GhcOptions -> [OutputSuffixes]
callOutputs options =
  OutputSuffixes (suffix "o" ghcOptObjSuffix) (suffix "hi" ghcOptHiSuffix)
    : [ OutputSuffixes (suffix "dyn_o" ghcOptDynObjSuffix) (suffix "dyn_hi" ghcOptDynHiSuffix)
      | flagToList (ghcOptDynLinkMode options) == [GhcStaticAndDynamic]
      ]
  where
    suffix defaultSuffix field = fromFlagOrDefault defaultSuffix (field options)

-- | The arguments of a call, each with the store object of the path it
-- names as context.
callArguments :: GhcCall -> [ContextText]
callArguments = ghcCallArgumentsWith textWithoutContext (pathWithStoreContext . T.pack)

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
