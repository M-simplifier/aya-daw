{-# LANGUAGE OverloadedStrings #-}
module Aya.Edit.Merge
  ( MergeRequest(..), Source(..), parseMerge, isMerge, under, maxSources, mergeProjects
  ) where

import Aya.Compile (Compilation, compiledProject)
import Aya.Edit.Protocol
import Aya.Project
import Control.Monad (foldM, unless)
import Data.Aeson hiding (Result)
import qualified Data.Aeson.KeyMap as Keys
import Data.List (find, sortOn)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector as Vector

data MergeRequest = MergeRequest Value (Maybe Text) [Source]
data Source = Scoped Value | Merged MergeRequest

maxSources :: Int
maxSources = 6

isMerge :: Value -> Bool
isMerge (Object o) = case Keys.lookup "request" o of
  Just (Object req) -> Keys.member "proposals" req
  _ -> Keys.member "proposals" o
isMerge _ = False

-- Count leaves before doing any score work, including when a previous merge
-- is supplied as a source. Every internal node must contribute two children.
parseMerge :: Value -> Result MergeRequest
parseMerge input = fst <$> parse maxSources input
  where
    parse budget value = do
      ensure (budget >= 2) "proposals" "merge-capacity" capacity
      (token, items) <- decodeAt "merge" (withObject "merge request" unwrap) value
      let positions = zip [0 :: Int ..] items
      (remaining, sources) <- foldM add (budget,[]) positions
      pure (MergeRequest value token (reverse sources),remaining)
    add (remaining, sources) (i, value) = under ("proposals[" <> display i <> "]") $
      if isMerge value
        then do
          (batch, remaining') <- parse remaining value
          pure (remaining',Merged batch:sources)
        else do
          ensure (remaining >= 1) "proposals" "merge-capacity" capacity
          pure (remaining - 1,Scoped value:sources)
    unwrap o = case Keys.lookup "request" o of
      Just r -> do
        only "report" ["request","revision","beforeCount","afterCount","changes","warnings"] o
        withObject "report.request" fields r
      Nothing -> fields o
    fields o = do
      only "merge request" ["revision","proposals"] o
      token <- o .:! "revision"
      items <- o .: "proposals" >>= withArray "proposals" (\xs -> do
        unless (Vector.length xs >= 2 && Vector.length xs <= maxSources) (fail (Text.unpack capacity))
        pure (Vector.toList xs))
      pure (token,items)
    capacity = "Use two to six original proposals per merge."

under :: Text -> Result a -> Result a
under prefix = either (Left . map beneath) Right
  where beneath e = e { errorPath = prefix <> "." <> errorPath e }

-- Notes are atomic at their stable occurrence ID. Curves have interval
-- support and keep both guard points so adjoining patches can share one.
data Slice = Slice
  { firstBeat :: Beat, lastBeat :: Beat, slicePoints :: [Point], sliceOrigin :: Text }

type Occurrences = Map.Map Id (Map.Map Id (Text, Maybe OccurrenceEdit))
type Lanes = Map.Map (Id, AutomationParameter) [Slice]

mergeProjects :: Compilation -> [(Text, Scope, Project)] -> Result Project
mergeProjects compiled proposals = do
  (notes, lanes) <- foldM collect (Map.empty, Map.empty) proposals
  curves <- Map.traverseWithKey checkLane lanes
  pure base
    { projectClips = map (updateClip notes) (projectClips base)
    , projectTracks = map (updateTrack (indexTracks curves)) (projectTracks base) }
  where
    base = compiledProject compiled
    collect (notes, lanes) (origin, scope, candidate) = do
      notes' <- foldM (collectClip origin) notes (zip (projectClips base) (projectClips candidate))
      let old = scopeTrack scope
          track = trackId old
          new = find ((== track) . trackId) (projectTracks candidate)
          previous = pointsByLane old
          first = scopeStart scope
          end = scopeEnd scope
          slices = Map.fromList
            [ ((track, parameter), [Slice first end inRange origin])
            | (parameter, points) <- maybe [] (Map.toList . pointsByLane) new
            , Map.lookup parameter previous /= Just points
            , let inRange = filter (\p -> first <= pointBeat p && pointBeat p <= end) points ]
      pure (notes', Map.unionWith (++) lanes slices)
    checkLane (track, parameter) slices = do
      let sorted = sortOn firstBeat slices
      sequence_ (zipWith (checkAdjacent track parameter) sorted (drop 1 sorted))
      pure sorted
    checkAdjacent track parameter left right = ensure independent location "merge-automation-conflict"
      (sliceOrigin left <> " writes " <> interval left <> " and " <> sliceOrigin right <> " writes "
        <> interval right <> ". Choose disjoint ranges with compatible boundary frames.")
      where
        end = lastBeat left
        first = firstBeat right
        anchor b s = find ((== b) . pointBeat) (slicePoints s)
        independent = (end < first && frameAt compiled end < frameAt compiled first)
          || (end == first && anchor end left == anchor first right)
        interval s = "[" <> time (firstBeat s) <> ", " <> time (lastBeat s) <> ")"
        time = display . beats
        location = "tracks." <> unId track <> ".automation." <> laneName
        laneName = case toJSON parameter of
          String tag -> tag
          _ -> display parameter

collectClip :: Text -> Occurrences -> (Clip, Clip) -> Result Occurrences
collectClip origin notes (before, after)
  | clipEdits before == clipEdits after = pure notes
  | otherwise = do
      let ident = clipId before
          already = Map.findWithDefault Map.empty ident notes
          old = indexEdits before
          new = indexEdits after
          different _ a b = if a == b then Nothing else Just (Just b)
          writes = Map.mergeWithKey different (Map.map (const Nothing)) (Map.map Just) old new
      case Map.lookupMin (Map.intersectionWith (,) already writes) of
        Nothing -> pure (Map.insert ident (Map.union already (Map.map (origin,) writes)) notes)
        Just (key, ((earlier, _), _)) -> failure
          ("clips." <> unId ident <> ".edits." <> unId key) "merge-note-conflict"
          (earlier <> " and " <> origin <> " both change note " <> unId ident <> "/" <> unId key <> ".")

indexEdits :: Clip -> Map.Map Id OccurrenceEdit
indexEdits = Map.fromList . map (\e -> (editKey e, e)) . clipEdits

updateClip :: Occurrences -> Clip -> Clip
updateClip notes clip = case Map.lookup (clipId clip) notes of
  Nothing -> clip
  Just writes -> clip {clipEdits = Map.elems (Map.mapMaybe id (Map.union (Map.map snd writes) old))}
  where old = Map.map Just (indexEdits clip)

pointsByLane :: Track -> Map.Map AutomationParameter [Point]
pointsByLane = Map.fromList . map (\a -> (automationParameter a, automationPoints a)) . trackAutomation

indexTracks :: Lanes -> Map.Map Id (Map.Map AutomationParameter [Slice])
indexTracks = Map.fromListWith Map.union . map entry . Map.toList
  where entry ((track, parameter), slices) = (track, Map.singleton parameter slices)

updateTrack :: Map.Map Id (Map.Map AutomationParameter [Slice]) -> Track -> Track
updateTrack tracks track = case Map.lookup (trackId track) tracks of
  Nothing -> track
  Just lanes -> track {trackAutomation = map (replace lanes) old ++ additions lanes}
  where
    old = trackAutomation track
    replace lanes lane = case Map.lookup (automationParameter lane) lanes of
      Nothing -> lane
      Just windows -> lane {automationPoints = splice (automationPoints lane) windows}
    additions lanes = [Automation parameter (splice [] windows)
      | (parameter, windows) <- Map.toList (Map.difference lanes (pointsByLane track))]

splice :: [Point] -> [Slice] -> [Point]
splice original [] = original
splice original (slice:rest) = earlier ++ middle ++ splice later rest
  where
    (earlier, remaining) = span ((< firstBeat slice) . pointBeat) original
    end = lastBeat slice
    later = dropWhile ((<= end) . pointBeat) remaining
    middle = case rest of
      next:_ | end == firstBeat next -> takeWhile ((< end) . pointBeat) (slicePoints slice)
      _ -> slicePoints slice
