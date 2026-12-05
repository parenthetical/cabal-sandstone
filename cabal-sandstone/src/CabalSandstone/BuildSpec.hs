-- | The component graph and the elaborated configuration of its source-backed
-- nodes. Graph identities, dependencies and what each node builds come from
-- 'ComponentPlan'; the elaborated packages supply unit ids, sources, Setup
-- flags and configure arguments.
module CabalSandstone.BuildSpec
  ( BuildPlan (..)
  , BuildSpec (..)
  , SetupDependency (..)
  , buildSpecComponentName
  , buildSpecKey
  , buildSpecUnitId
  , buildsLibrary
  , makeBuildPlan
  , pkgConfigModulesOf
  ) where

import Control.Monad (foldM, forM, unless)
import Data.Map (Map)
import Data.Map qualified as Map
import Distribution.Backpack (mkDefUnitId, unDefUnitId)
import Distribution.Backpack.ConfiguredComponent (ConfiguredComponent)
import Distribution.Backpack.LinkedComponent (LinkedComponent)
import Distribution.Client.InstallPlan qualified as InstallPlan
import Distribution.Client.ProjectPlanning (renameConfiguredComponent, renameLinkedComponent)
import Distribution.Client.ProjectPlanning.Types
import Distribution.Compat.Graph (IsNode (..))
import Distribution.Compat.Graph qualified as Graph
import Distribution.Package (ComponentId, UnitId, installedUnitId, newSimpleUnitId)
import Distribution.PackageDescription (BuildInfo (pkgconfigDepends), PackageDescription (..), PackageHeader, PkgconfigDependency (..), PkgconfigName, enabledComponents)
import Distribution.Pretty (prettyShow)
import Distribution.Solver.Types.ComponentPlan
import Distribution.Solver.Types.OptionalStanza (enableStanzas)
import Distribution.Solver.Types.SolverId (SolverId (..))
import Distribution.Types.Component (Component, componentBuildInfo, componentName)
import Distribution.Types.ComponentName (ComponentName (..))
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
  , buildSpecPackageHeader :: PackageHeader
  , buildSpecComponents :: [Component]
  -- ^ What the node builds: a component node's component, an
  -- instantiation's library, or a whole package's enabled components, in
  -- the package's order.
  , buildSpecLinking :: Maybe (ConfiguredComponent, LinkedComponent)
  -- ^ The component of a component or instantiation node, configured and
  -- mix-in linked as the component plan has it, with elaboration's
  -- component ids. 'Nothing' for a package built whole.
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

-- | The component of a component or instantiation node; 'Nothing' for a
-- package built whole.
buildSpecComponentName :: BuildSpec -> Maybe ComponentName
buildSpecComponentName spec = case buildSpecKey spec of
  PlanNodeKey _ component -> component
  PlanInstantiationKey _ component _ -> Just component

-- | Whether the node builds a library, which its install derivation then
-- registers. The install derivation runs @Setup build@ without targets, so
-- this doesn't depend on the targets, and switching targets doesn't change
-- the node's derivations.
buildsLibrary :: BuildSpec -> Bool
buildsLibrary = any (isLibrary . componentName) . buildSpecComponents
  where
    isLibrary (CLibName _) = True
    isLibrary _ = False

-- | The pkg-config modules of the components that a node builds, in the
-- order that elaboration lists them.
pkgConfigModulesOf :: BuildSpec -> [PkgconfigName]
pkgConfigModulesOf spec =
  [ name
  | component <- buildSpecComponents spec
  , PkgconfigDependency name _ <- pkgconfigDepends (componentBuildInfo component)
  ]

-- | Match component nodes to the elaborated units in this request. cabal
-- prunes both plans to the command's targets, so every source node and every
-- source unit must be matched exactly once.
makeBuildPlan :: ComponentPlan -> ElaboratedInstallPlan -> Either String BuildPlan
makeBuildPlan graph installPlan = do
  (nodeUnits, _unitTranslations) <-
    foldM translateNode (Map.empty, Map.empty) (Graph.revTopSort graph)
  let remainingUnits = Map.difference unitsById (Map.fromList [(elabUnitId unit, ()) | unit <- Map.elems nodeUnits])
  unless (Map.null remainingUnits) $
    Left ("source units without component-plan nodes: " ++ unwords (map prettyShow (Map.keys remainingUnits)))
  let remainingNodes = [key | node <- Graph.toList graph, isSourceNode node, let key = nodeKey node, not (Map.member key nodeUnits)]
  unless (null remainingNodes) $
    Left ("component-plan nodes without source units: " ++ unwords (map show remainingNodes))
  let elaboratedComponentIds =
        Map.fromList
          [ (plannedComponentId, elabComponentId unit)
          | (key, unit) <- Map.toList nodeUnits
          , Just node <- [Graph.lookup key graph]
          , plannedComponentId <- plannedComponentIdsOf node
          ]
      -- Installed units keep their ids in the plan, as in elaboration.
      toElaboratedComponentId componentId = Map.findWithDefault componentId componentId elaboratedComponentIds
  specs <- Map.traverseWithKey (makeSpec toElaboratedComponentId nodeUnits) nodeUnits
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

    isSourceNode = \case
      PlanPreExisting{} -> False
      PlanComponent planned -> isPlanned (plannedComponentPackage planned)
      PlanWholePackage planned -> isPlanned (plannedPackageId planned)
      PlanInstantiation _ -> True
    isPlanned = \case
      PlannedId _ -> True
      PreExistingId{} -> False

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
              (map newSimpleUnitId (plannedComponentIdsOf node))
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
              (map newSimpleUnitId (plannedComponentIdsOf node))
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

    makeSpec toElaboratedComponentId nodeUnits key unit = do
      let node = case Graph.lookup key graph of
            Just found -> found
            Nothing -> error ("component node disappeared: " ++ show key)
          renamedLinking (configured, linked) =
            ( renameConfiguredComponent toElaboratedComponentId configured
            , renameLinkedComponent toElaboratedComponentId linked
            )
          fromComponentNode planned =
            ( plannedComponentHeader planned
            , [plannedComponent planned]
            , renamedLinking <$> ((,) <$> plannedComponentConfigured planned <*> plannedComponentLinked planned)
            )
      setupDependencies <- traverse (setupDependency nodeUnits) (nodeSetupDependencies node)
      (header, components, linking) <- case node of
        PlanComponent planned -> return (fromComponentNode planned)
        -- An instantiation builds its indefinite library, whose node
        -- has the library.
        PlanInstantiation planned ->
          case Graph.lookup (PlanNodeKey (plannedInstantiationPackage planned) (Just (plannedInstantiationComponent planned))) graph of
            Just (PlanComponent library) -> return (fromComponentNode library)
            _ -> Left ("an instantiation without its library's node: " ++ show key)
        PlanWholePackage planned ->
          let description = plannedPackageDescription planned
           in return
                ( packageHeader description
                , enabledComponents (packageComponents description) (enableStanzas (plannedPackageStanzas planned))
                , Nothing
                )
        PlanPreExisting{} -> Left ("an installed unit with an elaborated unit: " ++ show key)
      return
        BuildSpec
          { buildSpecNode = node
          , buildSpecUnit = unit
          , buildSpecPackageHeader = header
          , buildSpecComponents = components
          , buildSpecLinking = linking
          , buildSpecDependencies =
              filter (/= key) (ordNub (nodeLibDependencies node ++ exeDependencyNodes node))
          , buildSpecExeDependencies =
              filter
                (\dependency -> dependency /= key && Map.member dependency nodeUnits)
                (ordNub (exeDependencyNodes node))
          , buildSpecSetupDependencies = setupDependencies
          }

    exeDependencyNodes = map plannedExeDependencyNode . nodeExeDependencies

    -- The 'planComponentId's of the components that a component or whole
    -- package node builds.
    plannedComponentIdsOf :: ComponentPlanNode -> [ComponentId]
    plannedComponentIdsOf = \case
      PlanComponent planned
        | PlannedId packageId <- plannedComponentPackage planned ->
            [planComponentId packageId (componentName (plannedComponent planned))]
      PlanWholePackage planned
        | PlannedId packageId <- plannedPackageId planned ->
            [planComponentId packageId component | component <- Map.keys (plannedPackageLinked planned)]
      _ -> []

    -- An installed library, or a source library of this request.
    setupDependency nodeUnits dependency = case Graph.lookup dependency graph of
      Just (PlanPreExisting _ installed) -> return (SetupDependency dependency (installedUnitId installed))
      _ -> case Map.lookup dependency nodeUnits of
        Just unit -> return (SetupDependency dependency (elabUnitId unit))
        Nothing -> Left ("a setup dependency without a unit in the request: " ++ show dependency)
