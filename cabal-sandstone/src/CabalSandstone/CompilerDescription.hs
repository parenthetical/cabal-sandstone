-- | What cabal's planner reads from the compiler, as a value. A
-- derivation produces it from @ghc@, so planning does not run @ghc@.
module CabalSandstone.CompilerDescription
  ( CompilerDescription (..)
  , compilerDescriptionBuilder
  , readCompilerDescription
  , builderVerbosity
  ) where

import Data.Binary qualified as Binary
import Data.ByteString.Lazy qualified as LBS
import Distribution.Client.IndexUtils (getInstalledPackages)
import Distribution.Simple.Compiler (Compiler, CompilerFlavor (GHC), PackageDBX (GlobalPackageDB))
import Distribution.Simple.Configure (configCompilerEx)
import Distribution.Simple.PackageIndex (InstalledPackageIndex)
import Distribution.Simple.Program.Db (ProgramDb, configureAllKnownPrograms, defaultProgramDb, restoreProgramDb)
import Distribution.Simple.Program.Builtin (builtinPrograms)
import Distribution.System (Platform)
import Distribution.Verbosity (Verbosity, defaultVerbosityHandles, mkVerbosity, normal)
import Data.Foldable (for_)
import Data.List qualified as List
import Data.Text qualified as T
import Distribution.Solver.Types.PkgConfigDb (PkgConfigDb, readPkgConfigDb)
import System.Environment (getEnv, setEnv)

import CabalSandstone.Derivations (fromArgumentLines)
import CabalSandstone.SystemDependencies
import System.FilePath ((</>))

data CompilerDescription = CompilerDescription
  { compiler :: Compiler
  , platform :: Platform
  , programDb :: ProgramDb
  , installedPackages :: InstalledPackageIndex
  -- ^ The packages of the compiler's global package database.
  , pkgConfigDb :: Maybe PkgConfigDb
  -- ^ What @pkg-config@ reports for the project's system dependencies,
  -- when @pkg-config@ is one of them.
  }

builderVerbosity :: Verbosity
builderVerbosity = mkVerbosity defaultVerbosityHandles normal

compilerDescriptionBuilder :: IO ()
compilerDescriptionBuilder = do
  ghc <- getEnv "ghc"
  outputPath <- getEnv "out"
  systemDependencies <- fromArgumentLines . T.pack <$> getEnv "systemDependencies"
  searchPath <- getEnv "PATH"
  setEnv "PATH" $ List.intercalate ":" (searchPath : map T.unpack (programDirectories systemDependencies))
  for_ (searchPathVariables systemDependencies) $ \(variable, value) ->
    setEnv (T.unpack variable) (T.unpack value)
  (configuredCompiler, configuredPlatform, compilerProgramDb) <-
    configCompilerEx
      (Just GHC)
      (Just (ghc </> "bin/ghc"))
      (Just (ghc </> "bin/ghc-pkg"))
      defaultProgramDb
      builderVerbosity
  configuredProgramDb <- configureAllKnownPrograms builderVerbosity compilerProgramDb
  globalPackages <- getInstalledPackages builderVerbosity configuredCompiler [GlobalPackageDB] configuredProgramDb
  systemPackages <- readPkgConfigDb builderVerbosity configuredProgramDb
  LBS.writeFile outputPath $
    Binary.encode (configuredCompiler, configuredPlatform, configuredProgramDb, globalPackages, systemPackages)

readCompilerDescription :: FilePath -> IO CompilerDescription
readCompilerDescription path = do
  (storedCompiler, storedPlatform, storedProgramDb, globalPackages, systemPackages) <- Binary.decode <$> LBS.readFile path
  pure CompilerDescription
    { compiler = storedCompiler
    , platform = storedPlatform
    -- The stored database has the configured programs only.
    , programDb = restoreProgramDb builtinPrograms storedProgramDb
    , installedPackages = globalPackages
    , pkgConfigDb = systemPackages
    }
