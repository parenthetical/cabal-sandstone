{-# LANGUAGE PatternSynonyms #-}

-- | Chooses the Hackage packages that test/compatibility/build-sample.sh
-- builds, reading the index with cabal-install from the CABAL_DIR in the
-- environment. Packages that come with the compiler aren't candidates,
-- since a dependency on them doesn't build them.
--
-- Usage: choose-sample INDEX-STATE GLOBAL-PACKAGES OUTPUT-DIRECTORY
--
-- GLOBAL-PACKAGES is the output of @ghc-pkg list --global --simple-output@
-- for the compiler that the harness builds with. The output directory
-- gets candidates.tsv; dependencies.tsv, the packages that each
-- candidate's library and executables depend on; sample.tsv; and
-- pkg-config-modules, the modules that any version of any package names
-- in pkgconfig-depends.
module Main (main) where

import Data.Foldable (toList)
import Data.Graph qualified as Graph
import Data.List (intercalate, maximumBy, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe, maybeToList)
import Data.Ord (Down (..), comparing)
import Data.Set (Set)
import Data.Set qualified as Set
import System.Environment (getArgs)
import System.Exit (die)
import System.FilePath ((</>))

import Distribution.Client.Config (loadConfig, savedGlobalFlags)
import Distribution.Client.GlobalFlags (withRepoContext)
import Distribution.Client.IndexUtils (getSourcePackagesAtIndexState)
import Distribution.Client.Types (UnresolvedSourcePackage)
import Distribution.Client.Types.SourcePackageDb (SourcePackageDb (..))
import Distribution.Compiler (AbiTag (NoAbiTag), CompilerFlavor (GHC), CompilerId (..), unknownCompilerInfo)
import Distribution.Package (packageName, packageVersion)
import Distribution.PackageDescription
import Distribution.PackageDescription.Configuration (finalizePD)
import Distribution.Parsec (simpleParsec)
import Distribution.Pretty (prettyShow)
import Distribution.Simple.Flag (pattern NoFlag)
import Distribution.Solver.Types.PackageIndex (allPackages, allPackagesByName)
import Distribution.Solver.Types.SourcePackage (SourcePackage (..))
import Distribution.System (Arch (X86_64), OS (Linux), Platform (..))
import Distribution.Types.ComponentRequestedSpec (ComponentRequestedSpec (..))
import Distribution.Types.DependencySatisfaction (DependencySatisfaction (..))
import Distribution.Types.MissingDependencyReason (MissingDependencyReason (..))
import Distribution.Verbosity (Verbosity, defaultVerbosityHandles, mkVerbosity, normal)
import Distribution.Version (Version, VersionRange, withinRange)
import Language.Haskell.Extension (Extension (..), KnownExtension (..))

data Candidate = Candidate
  { candidateId :: PackageIdentifier
  , hasLibrary :: Bool
  , executableNames :: [String]
  , testedWithCompiler :: Bool
  , features :: Set String
  , dependencyNames :: Set PackageName
  }

data RankedCandidate = RankedCandidate
  { candidate :: Candidate
  , reverseDependencies :: Int
  , directReverseDependencies :: Int
  }

main :: IO ()
main = do
  arguments <- getArgs
  (indexState, globalPackagesFile, outputDirectory) <- case arguments of
    [indexStateText, globalPackages, output] -> case simpleParsec indexStateText of
      Just indexState -> pure (indexState, globalPackages, output)
      Nothing -> die $ "not an index-state: " <> indexStateText
    _ -> die "Usage: choose-sample INDEX-STATE GLOBAL-PACKAGES OUTPUT-DIRECTORY"
  globalPackageIds <- traverse parsePackageId . words =<< readFile globalPackagesFile
  let globalPackages = Map.fromList [(pkgName globalPackageId, pkgVersion globalPackageId) | globalPackageId <- globalPackageIds]
  compilerVersion <- maybe (die "the global packages don't have ghc") pure (Map.lookup (mkPackageName "ghc") globalPackages)

  config <- loadConfig verbosity NoFlag
  SourcePackageDb{packageIndex, packagePreferences} <-
    withRepoContext verbosity (savedGlobalFlags config) $ \repoContext -> do
      (sourcePackages, _, _) <- getSourcePackagesAtIndexState verbosity repoContext (Just indexState) Nothing
      pure sourcePackages

  let candidates =
        mapMaybe (candidateOf compilerVersion globalPackages . latestPreferred packagePreferences)
          [ versions
          | versions@(first : _) <- allPackagesByName packageIndex
          , packageName first `Map.notMember` globalPackages
          ]
      ranked = rank candidates
  writeFile (outputDirectory </> "candidates.tsv") $ unlines $ tableRow candidateHeader : map (tableRow . candidateRow) ranked
  writeFile (outputDirectory </> "dependencies.tsv") $ unlines $
    tableRow ["name", "dependencies"]
      : [ tableRow [prettyShow (packageName candidateId), commaList (map prettyShow (Set.toList dependencyNames))]
        | Candidate{candidateId, dependencyNames} <- candidates
        ]
  writeFile (outputDirectory </> "sample.tsv") $ unlines $
    tableRow (candidateHeader <> ["reason"])
      : [tableRow (candidateRow rankedCandidate <> [reason]) | (rankedCandidate, reason) <- sampleOf ranked]
  writeFile (outputDirectory </> "pkg-config-modules") $ unlines $ Set.toList $ Set.fromList
    [ unPkgconfigName moduleName
    | package <- allPackages packageIndex
    , buildInfo <- conditionalBuildInfos (srcpkgDescription package)
    , PkgconfigDependency moduleName _ <- pkgconfigDepends buildInfo
    ]
  where
    parsePackageId text = maybe (die $ "not a package id: " <> text) pure (simpleParsec text)

verbosity :: Verbosity
verbosity = mkVerbosity defaultVerbosityHandles normal

-- | cabal-install's nonReinstallablePackages, which it doesn't export: a
-- plan always takes these from the compiler's global package database.
nonReinstallablePackages :: Set PackageName
nonReinstallablePackages = Set.fromList $ map mkPackageName
  ["base", "ghc-bignum", "ghc-internal", "ghc-prim", "ghc", "integer-gmp", "integer-simple", "template-haskell"]

-- | The latest version that the package's preferred-versions admit, or
-- the latest version when they admit none, like cabal's solver.
latestPreferred :: Map PackageName VersionRange -> [UnresolvedSourcePackage] -> UnresolvedSourcePackage
latestPreferred preferences = maximumBy (comparing (\package -> (isPreferred package, packageVersion package)))
  where
    isPreferred package = maybe True (withinRange (packageVersion package)) (Map.lookup (packageName package) preferences)

-- | The package as a dependency builds its library and executables, so
-- tests and benchmarks don't take part in choosing flags.
candidateOf :: Version -> Map PackageName Version -> UnresolvedSourcePackage -> Maybe Candidate
candidateOf compilerVersion globalPackages SourcePackage{srcpkgPackageId, srcpkgDescription} =
  case finalizePD mempty ComponentRequestedSpec{testsRequested = False, benchmarksRequested = False}
         admitsGlobalVersion (Platform X86_64 Linux) compilerInfo [] srcpkgDescription of
    Left _ -> Nothing
    Right (description, _flags)
      | null libraries && null executables' -> Nothing
      -- A custom Setup.hs is built against the compiler's own base too.
      | any excludesGlobalVersion setupDependencies -> Nothing
      | otherwise -> Just Candidate
          { candidateId = srcpkgPackageId
          , hasLibrary = not (null mainLibrary)
          , executableNames = map unComponentNameOf (Map.keys namedExecutables)
          , testedWithCompiler =
              or [flavor == GHC && compilerVersion `withinRange` range | (flavor, range) <- testedWith (packageHeader description)]
          , features = featuresOf srcpkgDescription description libraries (not (null subLibraries')) foreignLibraries executables'
          , dependencyNames = Set.delete (packageName srcpkgPackageId) $ Set.fromList $
              [depPkgName dependency | buildInfo <- buildInfos, dependency <- targetBuildDepends buildInfo]
                <> [packageName' | buildInfo <- buildInfos, ExeDependency packageName' _ _ <- buildToolDepends buildInfo]
          }
      where
        components = packageComponents description
        mainLibrary = filter (buildable . libBuildInfo) (maybeToList (library components))
        subLibraries' = filter (buildable . libBuildInfo) (Map.elems (subLibraries components))
        libraries = mainLibrary <> subLibraries'
        foreignLibraries = filter (buildable . foreignLibBuildInfo) (Map.elems (foreignLibs components))
        namedExecutables = Map.filter (buildable . buildInfo) (executables components)
        executables' = Map.elems namedExecutables
        buildInfos = map libBuildInfo libraries <> map foreignLibBuildInfo foreignLibraries <> map buildInfo executables'
        setupDependencies = maybe [] setupDepends (setupBuildInfo (packageHeader description))
  where
    compilerInfo = unknownCompilerInfo (CompilerId GHC compilerVersion) NoAbiTag
    excludesGlobalVersion dependency = case Map.lookup (depPkgName dependency) globalPackages of
      Just version ->
        depPkgName dependency `Set.member` nonReinstallablePackages
          && not (version `withinRange` depVerRange dependency)
      Nothing -> False
    admitsGlobalVersion dependency
      | excludesGlobalVersion dependency =
          Unsatisfied (WrongVersion (maybeToList (Map.lookup (depPkgName dependency) globalPackages)))
      | otherwise = Satisfied

-- | The build information of every component, in every conditional
-- branch.
conditionalBuildInfos :: GenericPackageDescription -> [BuildInfo]
conditionalBuildInfos generic = concat
  [ concatMap (toList . fmap libBuildInfo) (maybeToList (condLibrary generic))
  , concatMap (toList . fmap libBuildInfo) (condSubLibraries generic)
  , concatMap (toList . fmap foreignLibBuildInfo) (condForeignLibs generic)
  , concatMap (toList . fmap buildInfo) (condExecutables generic)
  , concatMap (toList . fmap testBuildInfo) (condTestSuites generic)
  , concatMap (toList . fmap benchmarkBuildInfo) (condBenchmarks generic)
  ]

-- | Test suites and benchmarks aren't built when the package is a
-- dependency, so they are recorded but not sampled.
recordedOnlyFeatures :: Set String
recordedOnlyFeatures = Set.fromList ["test-suites", "benchmarks"]

featuresOf :: GenericPackageDescription -> PackageDescription -> [Library] -> Bool -> [ForeignLib] -> [Executable] -> Set String
featuresOf generic description libraries hasSubLibraries foreignLibraries executables' = Set.fromList $ concat
  [ case buildType (packageHeader description) of
      Simple -> []
      Configure -> ["build-type-configure"]
      Make -> ["build-type-make"]
      Custom -> ["build-type-custom"]
      Hooks -> ["build-type-hooks"]
  , ["sublibraries" | hasSubLibraries]
  , ["foreign-libraries" | not (null foreignLibraries)]
  , ["executables" | not (null executables')]
  , ["test-suites" | not (null (condTestSuites generic))]
  , ["benchmarks" | not (null (condBenchmarks generic))]
  , ["backpack" | any (not . null . signatures) libraries || any (not . null . mixins) buildInfos]
  , ["template-haskell" | any runsSplices buildInfos]
  , ["c-sources" | any (not . null . cSources) buildInfos]
  , ["cxx-sources" | any (not . null . cxxSources) buildInfos]
  , ["asm-sources" | any (not . null . asmSources) buildInfos]
  , ["cmm-sources" | any (not . null . cmmSources) buildInfos]
  , ["pkgconfig-depends" | any (not . null . pkgconfigDepends) buildInfos]
  , ["extra-libraries" | any (not . null . extraLibs) buildInfos]
  , [if tool `elem` namedBuildTools then tool else "other-build-tools" | tool <- buildTools']
  , ["data-files" | not (null (dataFiles (packageHeader description)))]
  , ["includes" | any (\buildInfo -> not (null (includes buildInfo) && null (installIncludes buildInfo))) buildInfos]
  ]
  where
    buildInfos = map libBuildInfo libraries <> map foreignLibBuildInfo foreignLibraries <> map buildInfo executables'
    runsSplices buildInfo =
      any (`elem` [EnableExtension TemplateHaskell, EnableExtension QuasiQuotes])
        (defaultExtensions buildInfo <> otherExtensions buildInfo <> oldExtensions buildInfo)
    namedBuildTools = ["alex", "happy", "hsc2hs", "c2hs"]
    buildTools' =
      [prettyShow toolPackage | buildInfo <- buildInfos, ExeDependency toolPackage _ _ <- buildToolDepends buildInfo]
        <> [tool | buildInfo <- buildInfos, LegacyExeDependency tool _ <- buildTools buildInfo]

-- | Candidates with the most candidates that depend on them, directly or
-- not, first.
rank :: [Candidate] -> [RankedCandidate]
rank candidates =
  sortOn (\ranked -> (Down (reverseDependencies ranked), Down (directReverseDependencies ranked), candidateId (candidate ranked)))
    [ RankedCandidate
        { candidate = candidate'
        , reverseDependencies = length (Graph.reachable dependents vertex) - 1
        , directReverseDependencies = Map.findWithDefault 0 vertex directDependentCounts
        }
    | (vertex, candidate') <- zip [0 ..] candidates
    ]
  where
    vertexOf = Map.fromList (zip (map (packageName . candidateId) candidates) [0 ..])
    dependencyToDependentEdges =
      [ (dependencyVertex, dependentVertex)
      | (dependentVertex, candidate') <- zip [0 ..] candidates
      , Just dependencyVertex <- map (`Map.lookup` vertexOf) (Set.toList (dependencyNames candidate'))
      ]
    dependents = Graph.buildG (0, length candidates - 1) dependencyToDependentEdges
    directDependentCounts = Map.fromListWith (+) [(dependency, 1) | (dependency, _) <- dependencyToDependentEdges]

-- | Candidates whose tested-with names the compiler are more likely to
-- build with plain cabal.
sampleOf :: [RankedCandidate] -> [(RankedCandidate, String)]
sampleOf ranked = firstOfEachName $
  [ (rankedCandidate, "feature:" <> feature)
  | feature <- Set.toList sampledFeatures
  , rankedCandidate <- take 1 (filter (Set.member feature . features . candidate) testedFirst)
  ]
    <> [(rankedCandidate, "most-depended-on") | rankedCandidate <- take 200 ranked]
    <> [ (rankedCandidate, "combination:" <> show (round' + 1))
       | round' <- [0 .. 2]
       , members <- combinations
       , rankedCandidate <- take 1 (drop round' members)
       ]
  where
    sampledFeatures = Set.unions (map (features . candidate) ranked) `Set.difference` recordedOnlyFeatures
    -- Both the combinations and their members keep the order of testedFirst.
    combinations =
      map snd $ sortOn fst $ Map.elems $ Map.fromListWith (\(_, new) (position, old) -> (position, old <> new))
        [ (features (candidate rankedCandidate) `Set.difference` recordedOnlyFeatures, (position, [rankedCandidate]))
        | (position, rankedCandidate) <- zip [0 :: Int ..] testedFirst
        ]
    testedFirst = sortOn (Down . testedWithCompiler . candidate) ranked
    firstOfEachName = go Set.empty
      where
        go _ [] = []
        go seen ((rankedCandidate, reason) : rest)
          | name `Set.member` seen = go seen rest
          | otherwise = (rankedCandidate, reason) : go (Set.insert name seen) rest
          where name = packageName (candidateId (candidate rankedCandidate))

candidateHeader :: [String]
candidateHeader = ["name", "version", "reverse-dependencies", "direct-reverse-dependencies", "library", "executables", "tested-with-compiler", "features"]

candidateRow :: RankedCandidate -> [String]
candidateRow RankedCandidate{candidate = Candidate{candidateId, hasLibrary, executableNames, testedWithCompiler, features}, reverseDependencies, directReverseDependencies} =
  [ prettyShow (pkgName candidateId)
  , prettyShow (pkgVersion candidateId)
  , show reverseDependencies
  , show directReverseDependencies
  , if hasLibrary then "yes" else "no"
  , commaList executableNames
  , if testedWithCompiler then "yes" else "no"
  , commaList (Set.toList features)
  ]

commaList :: [String] -> String
commaList [] = "-"
commaList items = intercalate "," items

tableRow :: [String] -> String
tableRow = intercalate "\t"
