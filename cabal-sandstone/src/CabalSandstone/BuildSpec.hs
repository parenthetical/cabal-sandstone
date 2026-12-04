-- | The component graph and the elaborated configuration of its source-backed
-- nodes. Graph identities and dependencies come from 'ComponentPlan'; the
-- elaborated packages supply unit ids, sources, Setup flags and configure
-- arguments.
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
import Distribution.Compat.Graph (IsNode (..))
import Distribution.Compat.Graph qualified as Graph
import Distribution.Package (UnitId, installedUnitId, newSimpleUnitId)
import Distribution.Pretty (prettyShow)
import Distribution.Solver.Types.ComponentPlan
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

-- | A library that a custom setup script needs, and the unit id that the
-- script's compile names it by.
data SetupDependency = SetupDependency
  { setupDependencyKey :: PlanNodeKey
  , setupDependencyUnitId :: UnitId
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
  (nodeUnits, _unitTranslations) <-
    foldM translateNode (Map.empty, Map.empty) (Graph.revTopSort graph)
  let remainingUnits = Map.difference unitsById (Map.fromList [(elabUnitId unit, ()) | unit <- Map.elems nodeUnits])
  unless (Map.null remainingUnits) $
    Left ("source units without component-plan nodes: " ++ unwords (map prettyShow (Map.keys remainingUnits)))
  specs <- Map.traverseWithKey (makeSpec nodeUnits) nodeUnits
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

    translateNode (nodeUnits, unitTranslations) node = case node of
      PlanPreExisting _ installed ->
        let unitId = installedUnitId installed
         in return (nodeUnits, Map.insert unitId (unsafeMkDefUnitId unitId) unitTranslations)
      PlanComponent planned ->
        case plannedComponentPackage planned of
          PreExistingId{} -> return (nodeUnits, unitTranslations)
          PlannedId packageId ->
            translateOrdinary
              (PlanNodeKey (PlannedId packageId) (Just component))
              (packageId, Just component)
              [newSimpleUnitId (planComponentId packageId component)]
              (nodeUnits, unitTranslations)
        where
          component = componentName (plannedComponent planned)
      PlanWholePackage planned ->
        case plannedPackageId planned of
          PreExistingId{} -> return (nodeUnits, unitTranslations)
          PlannedId packageId ->
            translateOrdinary
              (PlanNodeKey (PlannedId packageId) Nothing)
              (packageId, Nothing)
              [newSimpleUnitId (planComponentId packageId component) | component <- Map.keys (plannedPackageLinked planned)]
              (nodeUnits, unitTranslations)
      PlanInstantiation planned -> do
        let packageId = case plannedInstantiationPackage planned of
              PlannedId sourceId -> sourceId
              PreExistingId sourceId _ -> sourceId
            component = plannedInstantiationComponent planned
        case Map.lookup (packageId, Just component) canonicalUnits of
          Nothing -> return (nodeUnits, unitTranslations)
          Just baseUnit -> do
            elaboratedWith <- forM (plannedInstantiationWith planned) $ \(Module plannedUnit moduleName) ->
              case Map.lookup (unDefUnitId plannedUnit) unitTranslations of
                Nothing -> Left ("no elaborated unit for plan unit " ++ prettyShow (unDefUnitId plannedUnit))
                Just translated -> return (Module translated moduleName)
            let actualUnitId = unDefUnitId (mkDefUnitId (elabComponentId baseUnit) elaboratedWith)
                plannedUnitId = unDefUnitId (mkDefUnitId (plannedInstantiationComponentId planned) (plannedInstantiationWith planned))
            case Map.lookup actualUnitId unitsById of
              Nothing -> return (nodeUnits, unitTranslations)
              Just actualUnit
                | elabIsCanonical actualUnit -> Left ("an instantiation is marked canonical: " ++ prettyShow actualUnitId)
                | elabInstantiatedWith actualUnit /= elaboratedWith -> Left ("instantiation modules differ for " ++ prettyShow actualUnitId)
                | otherwise ->
                    return
                      ( Map.insert (nodeKey node) actualUnit nodeUnits
                      , Map.insert plannedUnitId (unsafeMkDefUnitId actualUnitId) unitTranslations
                      )

    translateOrdinary key canonicalKey plannedUnitIds (nodeUnits, unitTranslations) =
      case Map.lookup canonicalKey canonicalUnits of
        Nothing -> return (nodeUnits, unitTranslations)
        Just unit ->
          return
            ( Map.insert key unit nodeUnits
            , foldl' (\translations plannedUnitId -> Map.insert plannedUnitId (unsafeMkDefUnitId (elabUnitId unit)) translations) unitTranslations plannedUnitIds
            )

    makeSpec nodeUnits key unit = do
      let node = case Graph.lookup key graph of
            Just found -> found
            Nothing -> error ("component node disappeared: " ++ show key)
      setupDependencies <- traverse (setupDependency nodeUnits) (nodeSetupDependencies node)
      return
        BuildSpec
          { buildSpecNode = node
          , buildSpecUnit = unit
          , buildSpecDependencies =
              filter (/= key) (ordNub (nodeLibDependencies node ++ exeDependencyNodes node))
          , buildSpecExeDependencies =
              filter
                (\dependency -> dependency /= key && Map.member dependency nodeUnits)
                (ordNub (exeDependencyNodes node))
          , buildSpecSetupDependencies = setupDependencies
          }

    exeDependencyNodes = map plannedExeDependencyNode . nodeExeDependencies

    -- An installed library, or a source library of this request.
    setupDependency nodeUnits dependency = case Graph.lookup dependency graph of
      Just (PlanPreExisting _ installed) -> return (SetupDependency dependency (installedUnitId installed))
      _ -> case Map.lookup dependency nodeUnits of
        Just unit -> return (SetupDependency dependency (elabUnitId unit))
        Nothing -> Left ("a setup dependency without a unit in the request: " ++ show dependency)
