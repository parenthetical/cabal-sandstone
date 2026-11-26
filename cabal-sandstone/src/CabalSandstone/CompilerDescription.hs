-- | What cabal's planner reads from the compiler, as a value. A
-- derivation produces it from @ghc@, so planning does not run @ghc@.
module CabalSandstone.CompilerDescription
  ( CompilerDescription (..)
  , compilerDescriptionBuilder
  , readCompilerDescription
  , requireSupportedCompiler
  , builderVerbosity
  ) where

import Control.Monad (when)
import Data.Binary qualified as Binary
import Data.ByteString.Lazy qualified as LBS
import Distribution.Client.IndexUtils (getInstalledPackages)
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Compiler (Compiler, CompilerFlavor (GHC), PackageDBX (GlobalPackageDB), compilerId, compilerVersion)
import Distribution.Simple.Configure (configCompilerEx)
import Distribution.Simple.PackageIndex (InstalledPackageIndex)
import Distribution.Simple.Program.Db (ProgramDb, configureAllKnownPrograms, defaultProgramDb, restoreProgramDb)
import Distribution.Simple.Program.Builtin (builtinPrograms)
import Distribution.System (Platform)
import Distribution.Verbosity (Verbosity, defaultVerbosityHandles, mkVerbosity, normal)
import Distribution.Version (mkVersion)
import Data.List qualified as List
import Data.Text qualified as T
import System.Environment (getEnv, setEnv)
import System.Exit (die)

import CabalSandstone.Derivations (fromArgumentLines)
import CabalSandstone.SystemDependencies
import System.FilePath ((</>))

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

compilerDescriptionBuilder :: IO ()
compilerDescriptionBuilder = do
  ghc <- getEnv "ghc"
  outputPath <- getEnv "out"
  systemDependencies <- fromArgumentLines . T.pack <$> getEnv "systemDependencies"
  searchPath <- getEnv "PATH"
  setEnv "PATH" $ List.intercalate ":" (searchPath : map T.unpack (programDirectories systemDependencies))
  (configuredCompiler, configuredPlatform, compilerProgramDb) <-
    configCompilerEx
      (Just GHC)
      (Just (ghc </> "bin/ghc"))
      (Just (ghc </> "bin/ghc-pkg"))
      defaultProgramDb
      builderVerbosity
  requireSupportedCompiler configuredCompiler
  configuredProgramDb <- configureAllKnownPrograms builderVerbosity compilerProgramDb
  globalPackages <- getInstalledPackages builderVerbosity configuredCompiler [GlobalPackageDB] configuredProgramDb
  LBS.writeFile outputPath $
    Binary.encode (configuredCompiler, configuredPlatform, configuredProgramDb, globalPackages)

readCompilerDescription :: FilePath -> IO CompilerDescription
readCompilerDescription path = do
  (storedCompiler, storedPlatform, storedProgramDb, globalPackages) <- Binary.decode <$> LBS.readFile path
  pure CompilerDescription
    { compiler = storedCompiler
    , platform = storedPlatform
    -- The stored database has the configured programs only.
    , programDb = restoreProgramDb builtinPrograms storedProgramDb
    , installedPackages = globalPackages
    }
