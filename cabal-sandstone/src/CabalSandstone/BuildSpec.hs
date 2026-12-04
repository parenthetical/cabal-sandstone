-- | The component graph and the elaborated configuration of its source-backed
-- nodes. Graph identities and library and executable dependencies come from
-- 'ComponentPlan'; the elaborated packages supply setup dependencies, sources,
-- Setup flags and configure arguments.
module CabalSandstone.BuildSpec
  ( BuildPlan (..)
  , BuildSpec (..)
  , SetupDependency (..)
  , buildSpecKey
  , buildSpecUnitId
  , makeBuildPlan
  ) where

import Control.Monad (foldM, forM, unless)
import Data.Map (Map)
import Data.Map qualified as Map
import Distribution.Backpack (mkDefUnitId, unDefUnitId)
import Distribution.Client.InstallPlan qualified as InstallPlan
import Distribution.Client.ProjectPlanning.Types
import Distribution.Client.Types.ConfiguredId (ConfiguredId, confInstId)
import Distribution.Compat.Graph (IsNode (..))
import Distribution.Compat.Graph qualified as Graph
import Distribution.InstalledPackageInfo qualified as IPI
import Distribution.Package (UnitId, installedUnitId, newSimpleUnitId)
import Distribution.Pretty (prettyShow)
import Distribution.Solver.Types.ComponentPlan
import Distribution.Solver.Types.InstSolverPackage (InstSolverPackage (..))
import Distribution.Solver.Types.SolverId (SolverId (..))
import Distribution.Types.Component (componentName)
import Distribution.Types.Module (Module (..))
import Distribution.Types.UnitId (unsafeMkDefUnitId)
import Distribution.Utils.Generic (ordNub)

-- | The source-backed nodes of a build, indexed independently of elaborated
-- unit IDs. 'buildPlanKeysByUnitId' is for request roots and output names,
-- not dependency edges.
data BuildPlan = BuildPlan
  { buildPlanSpecs :: Map PlanNodeKey BuildSpec
  , buildPlanKeysByUnitId :: Map UnitId PlanNodeKey
  }

data BuildSpec = BuildSpec
  { buildSpecNode :: ComponentPlanNode
  , buildSpecUnit :: ElaboratedConfiguredPackage
  , buildSpecDependencies :: [PlanNodeKey]
  , buildSpecExeDependencies :: [PlanNodeKey]
  , buildSpecSetupDependencies :: [SetupDependency]
  }

data SetupDependency = SetupDependency
  { setupDependencyKey :: PlanNodeKey
  , setupDependencyConfiguredId :: ConfiguredId
  , setupDependencyPromised :: Bool
  }

buildSpecKey :: BuildSpec -> PlanNodeKey
buildSpecKey = nodeKey . buildSpecNode

buildSpecUnitId :: BuildSpec -> UnitId
buildSpecUnitId = elabUnitId . buildSpecUnit

-- | Match component nodes to the elaborated units in this request. The
-- component plan can be complete while the elaborated plan is improved and
-- target-pruned, so absent source nodes are skipped and every present source
-- unit must be matched exactly once.
makeBuildPlan :: ComponentPlan -> ElaboratedInstallPlan -> Either String BuildPlan
makeBuildPlan graph installPlan = do
  (nodeUnits, _unitTranslations, componentIdKeys) <-
    foldM translateNode (Map.empty, Map.empty, Map.empty) (Graph.revTopSort graph)
  let remainingUnits = Map.difference unitsById (Map.fromList [(elabUnitId unit, ()) | unit <- Map.elems nodeUnits])
  unless (Map.null remainingUnits) $
    Left ("source units without component-plan nodes: " ++ unwords (map prettyShow (Map.keys remainingUnits)))
  specs <- Map.traverseWithKey (makeSpec nodeUnits componentIdKeys) nodeUnits
  return
    BuildPlan
      { buildPlanSpecs = specs
      , buildPlanKeysByUnitId = Map.fromList [(elabUnitId unit, key) | (key, unit) <- Map.toList nodeUnits]
      }
  where
    sourceUnits =
      [ unit
      | planUnit <- InstallPlan.toList installPlan
      , unit <- case planUnit of
          InstallPlan.Configured unit -> [unit]
          InstallPlan.Installed unit -> [unit]
          InstallPlan.PreExisting _ -> []
      ]
    unitsById = Map.fromList [(elabUnitId unit, unit) | unit <- sourceUnits]
    canonicalUnits = Map.fromList
      [ ((elabPkgSourceId unit, componentNameOf unit), unit)
      | unit <- sourceUnits
      , elabIsCanonical unit
      ]
    componentNameOf unit = case elabPkgOrComp unit of
      ElabComponent component -> compComponentName component
      ElabPackage _ -> Nothing

    translateNode (nodeUnits, unitTranslations, componentIdKeys) node = case node of
      PlanPreExisting solverId installed ->
        let key = PlanNodeKey solverId Nothing
            unitId = installedUnitId installed
         in return
              ( nodeUnits
              , Map.insert unitId (unsafeMkDefUnitId unitId) unitTranslations
              , Map.insert (IPI.installedComponentId (instSolverPkgIPI installed)) key componentIdKeys
              )
      PlanComponent planned ->
        case plannedComponentPackage planned of
          PreExistingId{} -> return (nodeUnits, unitTranslations, componentIdKeys)
          PlannedId packageId ->
            translateOrdinary
              (PlanNodeKey (PlannedId packageId) (Just component))
              (packageId, Just component)
              [newSimpleUnitId (planComponentId packageId component)]
              (nodeUnits, unitTranslations, componentIdKeys)
        where
          component = componentName (plannedComponent planned)
      PlanWholePackage planned ->
        case plannedPackageId planned of
          PreExistingId{} -> return (nodeUnits, unitTranslations, componentIdKeys)
          PlannedId packageId ->
            translateOrdinary
              (PlanNodeKey (PlannedId packageId) Nothing)
              (packageId, Nothing)
              [newSimpleUnitId (planComponentId packageId component) | component <- Map.keys (plannedPackageLinked planned)]
              (nodeUnits, unitTranslations, componentIdKeys)
      PlanInstantiation planned -> do
        let packageId = case plannedInstantiationPackage planned of
              PlannedId sourceId -> sourceId
              PreExistingId sourceId _ -> sourceId
            component = plannedInstantiationComponent planned
        case Map.lookup (packageId, Just component) canonicalUnits of
          Nothing -> return (nodeUnits, unitTranslations, componentIdKeys)
          Just baseUnit -> do
            elaboratedWith <- forM (plannedInstantiationWith planned) $ \(Module plannedUnit moduleName) ->
              case Map.lookup (unDefUnitId plannedUnit) unitTranslations of
                Nothing -> Left ("no elaborated unit for plan unit " ++ prettyShow (unDefUnitId plannedUnit))
                Just translated -> return (Module translated moduleName)
            let actualUnitId = unDefUnitId (mkDefUnitId (elabComponentId baseUnit) elaboratedWith)
                plannedUnitId = unDefUnitId (mkDefUnitId (plannedInstantiationComponentId planned) (plannedInstantiationWith planned))
            case Map.lookup actualUnitId unitsById of
              Nothing -> return (nodeUnits, unitTranslations, componentIdKeys)
              Just actualUnit
                | elabIsCanonical actualUnit -> Left ("an instantiation is marked canonical: " ++ prettyShow actualUnitId)
                | elabInstantiatedWith actualUnit /= elaboratedWith -> Left ("instantiation modules differ for " ++ prettyShow actualUnitId)
                | otherwise ->
                    return
                      ( Map.insert (nodeKey node) actualUnit nodeUnits
                      , Map.insert plannedUnitId (unsafeMkDefUnitId actualUnitId) unitTranslations
                      , Map.insert (elabComponentId actualUnit) (nodeKey node) componentIdKeys
                      )

    translateOrdinary key canonicalKey plannedUnitIds (nodeUnits, unitTranslations, componentIdKeys) =
      case Map.lookup canonicalKey canonicalUnits of
        Nothing -> return (nodeUnits, unitTranslations, componentIdKeys)
        Just unit ->
          return
            ( Map.insert key unit nodeUnits
            , foldl' (\translations plannedUnitId -> Map.insert plannedUnitId (unsafeMkDefUnitId (elabUnitId unit)) translations) unitTranslations plannedUnitIds
            , Map.insert (elabComponentId unit) key componentIdKeys
            )

    makeSpec nodeUnits componentIdKeys key unit = do
      let node = case Graph.lookup key graph of
            Just found -> found
            Nothing -> error ("component node disappeared: " ++ show key)
      setupDependencies <- traverse (resolveSetupDependency componentIdKeys) (elabSetupDependencies unit)
      return
        BuildSpec
          { buildSpecNode = node
          , buildSpecUnit = unit
          , buildSpecDependencies = filter (/= key) (nodeNeighbors node)
          , buildSpecExeDependencies =
              filter
                (\dependency -> dependency /= key && Map.member dependency nodeUnits)
                (ordNub (map plannedExeDependencyNode (nodeExeDependencies node)))
          , buildSpecSetupDependencies = setupDependencies
          }

    resolveConfiguredId componentIdKeys componentId =
      case Map.lookup componentId componentIdKeys of
        Just key -> return key
        Nothing -> Left ("no component-plan node for component " ++ prettyShow componentId)

    resolveSetupDependency componentIdKeys (configuredId, promised) = do
      key <- resolveConfiguredId componentIdKeys (confInstId configuredId)
      return
        SetupDependency
          { setupDependencyKey = key
          , setupDependencyConfiguredId = configuredId
          , setupDependencyPromised = promised
          }
