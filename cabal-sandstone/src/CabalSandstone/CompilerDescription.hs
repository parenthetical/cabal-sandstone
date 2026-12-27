-- | What cabal's planner reads from the compiler, as a value. A
-- derivation produces it from @ghc@, so planning does not run @ghc@.
module CabalSandstone.CompilerDescription
  ( CompilerDescription (..)
  , compilerDescriptionDerivation
  , compilerDescriptionBuilder
  , readCompilerDescription
  , requireSupportedCompiler
  , builderVerbosity
  ) where

import Control.Monad (filterM, when)
import Distribution.Client.IndexUtils (getInstalledPackages)
import Distribution.Client.ProjectBuilding.BuildBackend qualified as BuildBackend
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Compiler (Compiler, CompilerFlavor (GHC), PackageDBX (GlobalPackageDB), compilerId, compilerVersion)
import Distribution.Simple.Configure (configCompilerEx)
import Distribution.Simple.PackageIndex (InstalledPackageIndex)
import Distribution.Simple.Program.Db (ProgramDb, configureAllKnownPrograms, defaultProgramDb, userSpecifyPaths)
import Distribution.System (Platform)
import Distribution.Verbosity (Verbosity, defaultVerbosityHandles, mkVerbosity, normal)
import Distribution.Version (mkVersion)
import Data.List qualified as List
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.Environment (getEnv, setEnv)
import System.Exit (die)
import System.Nix.Derivation (DerivationOutputs)
import System.Nix.DerivedPath (SingleDerivedPath)
import Sandstone.StringContext (ContextDerivation)

import CabalSandstone.CompilerPrograms
import CabalSandstone.Derivations (BuilderKind (CompilerDescriptionBuilder), Builders, OutputKind (ValueOutput), argumentLines, builderDerivation, fromArgumentLines, rendered)
import CabalSandstone.SystemDependencies
import CabalSandstone.Tools (Tools)

data CompilerDescription = CompilerDescription
  { compiler :: Compiler
  , platform :: Platform
  , programDb :: ProgramDb
  , installedPackages :: InstalledPackageIndex
  -- ^ The packages of the compiler's global package database.
  }

builderVerbosity :: Verbosity
builderVerbosity = mkVerbosity defaultVerbosityHandles normal

-- | Modules compile with -fno-write-if-self-recomp, which GHC 9.14 added,
-- because early cutoff compares whole interface files.
requireSupportedCompiler :: Compiler -> IO ()
requireSupportedCompiler configured =
  when (compilerVersion configured < mkVersion [9, 14]) $
    die $ "cabal-sandstone needs GHC 9.14 or later, not " <> prettyShow (compilerId configured)

-- | Shared, so that cabal plans with the compiler description that the
-- project derivation builds with.
compilerDescriptionDerivation :: Builders -> Tools -> SingleDerivedPath -> [SingleDerivedPath] -> ContextDerivation DerivationOutputs
compilerDescriptionDerivation builders tools ghc systemDependencies =
  builderDerivation builders tools "compiler-description" ValueOutput CompilerDescriptionBuilder
    [ ("ghc", rendered ghc)
    , ("systemDependencies", argumentLines (map rendered systemDependencies))
    ]

compilerDescriptionBuilder :: IO ()
compilerDescriptionBuilder = do
  ghc <- getEnv "ghc"
  outputPath <- getEnv "out"
  systemDependencies <- fromArgumentLines . T.pack <$> getEnv "systemDependencies"
  searchPath <- getEnv "PATH"
  setEnv "PATH" $ List.intercalate ":" (searchPath : map T.unpack (programDirectories systemDependencies))
  compilerPrograms <- findCompilerPrograms ghc
  auxiliaryPrograms <- filterM (doesFileExist . snd)
    [ (name, compilerProgram compilerPrograms name)
    | name <- ["hsc2hs", "haddock", "hpc", "runghc"]
    ]
  (configuredCompiler, configuredPlatform, compilerProgramDb) <-
    configCompilerEx
      (Just GHC)
      (Just (compilerGhc compilerPrograms))
      (Just (compilerGhcPkg compilerPrograms))
      (userSpecifyPaths auxiliaryPrograms defaultProgramDb)
      builderVerbosity
  requireSupportedCompiler configuredCompiler
  configuredProgramDb <- configureAllKnownPrograms builderVerbosity compilerProgramDb
  globalPackages <- getInstalledPackages builderVerbosity configuredCompiler [GlobalPackageDB] configuredProgramDb
  BuildBackend.writeCompilerDescription outputPath configuredCompiler configuredPlatform configuredProgramDb globalPackages

readCompilerDescription :: FilePath -> IO CompilerDescription
readCompilerDescription path = do
  (storedCompiler, storedPlatform, storedProgramDb, globalPackages) <- BuildBackend.readCompilerDescription path
  pure CompilerDescription
    { compiler = storedCompiler
    , platform = storedPlatform
    , programDb = storedProgramDb
    , installedPackages = globalPackages
    }
