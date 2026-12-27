-- | The derivations that compile a unit's C, C++, assembly and C--
-- sources. They don't read the Haskell modules, so a module edit doesn't
-- build them again.
module CabalSandstone.ExtraSources
  ( ExtraSourcesInputs (..)
  , extraSourcesEnvironment
  , extraSourcesPlanBuilder
  , extraSourceCommandsName
  , readExtraSourceCommands
  ) where

import Control.Monad.IO.Class (liftIO)
import Data.List qualified as List
import Data.Map qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Traversable (for)
import Data.Vector qualified as V
import Distribution.Simple.Setup (ExtraSourceCommand (..), readCommandsFile)
import System.Directory (doesFileExist)
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.Nix.DerivedPath (SingleDerivedPath)
import System.Nix.Placeholder (createPlaceholder, renderPlaceholder)
import System.Process (callProcess)
import Sandstone.StringContext (ContextDerivation (..), ContextText, contextText, textWithoutContext)

import Sandstone.CompileModules
import Sandstone.RemoteStore
import Sandstone.WriteDerivation (StoreOperations (..), bad, bashBuilderScript, object, out, outputsFromList)

import CabalSandstone.CompilerPrograms
import CabalSandstone.Derivations
import CabalSandstone.ExtraSourceObjects (extraSourceObjectsScript)
import CabalSandstone.GhcArguments (callArguments)
import CabalSandstone.ModuleMap (dependencyPackageDatabase)
import CabalSandstone.Tools

data ExtraSourcesInputs = ExtraSourcesInputs
  { extraSourcesGhc :: ContextText
  , extraSourcesSkeleton :: ContextText
  -- ^ The package's skeleton. It has every file but the Haskell modules'
  -- contents, since a source can include any file of the package.
  , extraSourcesConfigured :: ContextText
  -- ^ The output of the unit's configure derivation, with the compiler
  -- calls of the extra sources.
  , extraSourcesInstalledPackageDatabase :: SingleDerivedPath
  -- ^ The package database of the installed dependencies, whose entries
  -- name the dependencies' include directories. The derivation doesn't
  -- wait for it.
  , extraSourcesBuildTools :: [ContextText]
  , extraSourcesPkgConfigDirectoryLists :: [ContextText]
  , extraSourcesSystemDependencies :: [ContextText]
  , extraSourcesLibraryOutputs :: [ContextText]
  }

extraSourcesEnvironment :: ExtraSourcesInputs -> [(Text, ContextText)]
extraSourcesEnvironment inputs =
  [ ("ghc", extraSourcesGhc inputs)
  , ("skeleton", extraSourcesSkeleton inputs)
  , ("configured", extraSourcesConfigured inputs)
  , ("installedPackageDatabase", derivingPathText (extraSourcesInstalledPackageDatabase inputs))
  , ("buildTools", argumentLines (extraSourcesBuildTools inputs))
  , ("pkgConfigDirectoryLists", argumentLines (extraSourcesPkgConfigDirectoryLists inputs))
  , ("systemDependencies", argumentLines (extraSourcesSystemDependencies inputs))
  , ("libraryOutputs", argumentLines (extraSourcesLibraryOutputs inputs))
  ]

-- | Write a compile derivation per extra source, and register as @out@ a
-- derivation whose output is the index of their objects
-- ("CabalSandstone.ExtraSourceObjects"). The index refers to the compile
-- outputs, so it keeps them alive.
extraSourcesPlanBuilder :: IO ()
extraSourcesPlanBuilder = do
  let storePathFromEnvironment variable = either fail pure . parseStorePath . T.pack =<< getEnv variable
      storePathsFromEnvironment variable =
        traverse (either fail pure . parseStorePath) . fromArgumentLines . T.pack =<< getEnv variable
  ghc <- storePathFromEnvironment "ghc"
  compilerPrograms <- findCompilerPrograms (T.unpack (contextText (renderStorePath ghc)))
  skeletonDirectory <- T.pack <$> getEnv "skeleton"
  skeleton <- either fail pure (storeObjectOf skeletonDirectory)
  let skeletonSubpath = T.dropWhile (== '/') (T.drop (T.length (contextText (renderStorePath skeleton))) skeletonDirectory)
  configuredDirectory <- getEnv "configured"
  configured <- either fail pure (storeObjectOf (T.pack configuredDirectory))
  installedPackageDatabase <- either fail pure . parseDerivingPath . T.pack =<< getEnv "installedPackageDatabase"
  buildTools <- storePathsFromEnvironment "buildTools"
  pkgConfigDirectoryLists <- storePathsFromEnvironment "pkgConfigDirectoryLists"
  systemDependencies <- storePathsFromEnvironment "systemDependencies"
  libraryOutputs <- storePathsFromEnvironment "libraryOutputs"
  tools <- toolsFromEnvironment id
  platform <- T.pack <$> getEnv "system"
  planName <- T.pack <$> getEnv "name"
  indexName <- case T.stripSuffix ".drv" planName of
    Nothing -> fail $ "the name of an extra sources derivation must end in .drv, because its output is a derivation: " <> show planName
    Just name -> pure name
  buildTop <- getEnv "NIX_BUILD_TOP"
  extraSourceCommands <- readExtraSourceCommands configuredDirectory

  -- A source can be in the package or one that a preprocessor wrote to
  -- the configured build directory.
  let workingDirectoryName = "work"
      work = buildTop </> workingDirectoryName
  callProcess "cp" ["-r", "--no-preserve=mode", T.unpack skeletonDirectory, work]
  callProcess "cp" ["-rT", "--no-preserve=mode", configuredDirectory </> "dist", work </> "dist"]

  connection <- builderStoreConnection
  indexOrError <- runBuilderRpc connection $ do
    let options = CompileOptions
          { ghcPath = opaque ghc
          , ghcProgramName = T.pack (compilerGhcName compilerPrograms)
          , bashPath = opaque (bash tools)
          , coreutilsPath = opaque (coreutils tools)
          , buildPlatform = platform
          , moduleCompileCalls = []
          , workingDirectory = T.pack workingDirectoryName
          , outputDirectory = "."
          -- Cabal turns what pkg-config reports into flags with the
          -- libraries' include directories, which are in the closures of
          -- the pkg-config directory lists.
          , flagInputs = map opaque (pkgConfigDirectoryLists <> systemDependencies <> libraryOutputs)
          , toolPaths = map opaque (buildTools <> systemDependencies)
          , workingDirectoryEntries =
              [ WorkingDirectoryEntry "." (opaque skeleton) skeletonSubpath
              , WorkingDirectoryEntry "dist" (opaque configured) "dist"
              , WorkingDirectoryEntry dependencyPackageDatabase installedPackageDatabase ""
              ]
          , allowSubstitutes = False
          }
    objects <- fmap concat $ for extraSourceCommands $ \(sourceFile, commands) -> do
      sourceDrv <- writeSourceDerivation storeDir remoteStoreOps options work sourceFile
        [ SourceCompileCall
            { sourceCompileArguments = callArguments (extraSourceCall command)
            , sourceCompileObjectFile = T.pack (extraSourceObjectFile command)
            }
        | command <- commands
        ]
      liftIO $ T.putStrLn $ "compile " <> T.pack sourceFile <> ": " <> contextText (renderStorePath sourceDrv)
      pure [(extraSourceObjectFile command, builtOutput object (opaque sourceDrv)) | command <- commands]
    Right index <- insertDerivation remoteStoreOps $ ContextDerivation
      { contextDerivationName = bad indexName
      , contextDerivationOutputs = outputsFromList [out]
      , contextDerivationPlatform = platform
      , contextDerivationBuilder = renderStorePath (bash tools) <> "/bin/bash"
      , contextDerivationArgs = V.fromList $
          [ "-c"
          , bashBuilderScript (map textWithoutContext extraSourceObjectsScript)
          , "index"
          ]
          <> concat [[textWithoutContext (T.pack objectFile), rendered objectOutput] | (objectFile, objectOutput) <- objects]
      , contextDerivationEnv = Map.fromList
          [ ("out", textWithoutContext $ renderPlaceholder $ createPlaceholder out)
          , ("PATH", renderStorePath (coreutils tools) <> "/bin")
          , disallowSubstitutes
          ]
      }
    registerOutput index out
    pure index
  index <- either (fail . show) pure indexOrError
  T.putStrLn $ "extra sources: " <> contextText (renderStorePath index)

-- | The file of the configure derivation's output with the compiler calls
-- of the unit's C, C++, assembly and C-- sources. Cabal writes it only for
-- a unit that has such sources.
extraSourceCommandsName :: FilePath
extraSourceCommandsName = "extra-source-commands"

-- | The compiler calls of a unit's extra sources, by source, one call
-- per way.
readExtraSourceCommands :: FilePath -> IO [(FilePath, [ExtraSourceCommand])]
readExtraSourceCommands configuredDirectory = do
  let file = configuredDirectory </> extraSourceCommandsName
  exists <- doesFileExist file
  commands <- if exists then either fail pure =<< readCommandsFile file else pure []
  pure
    [ (source, filter ((== source) . extraSourceFile) commands)
    | source <- List.nub (map extraSourceFile commands)
    ]
