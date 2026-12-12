{-# LANGUAGE OverloadedStrings #-}
-- | The editor, CLI and agent bridge use the same pure selection, preview
-- and checked commit. No command in this module writes a project or plays it.
module Aya.Edit (query, propose, apply, editSchema) where

import Aya.Compile
import qualified Aya.Conductor as Clock
import Aya.Edit.Automation
import Aya.Edit.Notes
import Aya.Edit.Protocol
import Aya.Project
import Control.Monad (foldM, when)
import Data.Aeson (Value(..), object, (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Text (Text)

-- | Return only the score fragment requested by the caller. A note crossing
-- either boundary is context, never an implicit permission to change its tail.
query :: Project -> Value -> Either [DomainError] Value
query project input = do
  compiled <- compileProject project
  scope <- parseScope project input
  part <- selectPart compiled scope
  validateLane scope
  let track = scopeTrack scope
      timeline = compiledTimeline compiled
      first = scopeStart scope
      end = scopeEnd scope
      notes = selectedNotes scope compiled
      crossing = crossingNotes scope compiled
      markers =
        [object ["name" .= Clock.resolvedMarkerName m,"beat" .= beat (Clock.resolvedMarkerBeat m)
                ,"frame" .= Clock.resolvedMarkerFrame m]
        | m <- Clock.timelineMarkers timeline
        , let t = beat (Clock.resolvedMarkerBeat m), first <= t && t < end]
  pure $ object
    [ "revision" .= revision project scope, "scope" .= scopeJSON scope
    , "start" .= first, "end" .= end, "beatsPerBar" .= projectBeatsPerBar project
    , "startFrame" .= frameAt compiled first, "endFrame" .= frameAt compiled end
    , "markers" .= markers, "tuning" .= projectTuning project
    , "tracks" .= [object ["id" .= trackId track, "name" .= trackName track, "instrument" .= trackInstrument track
                   , "gain" .= trackGain track, "pan" .= trackPan track, "mute" .= trackMute track, "solo" .= trackSolo track]]
    , "clips" .= describeClips scope compiled, "notes" .= notes, "crossing" .= crossing
    , "omitted" .= omittedNotes project part, "editedNoteIds" .= changedIds part
    , "automation" .= describeLanes compiled scope
    , "warnings" .= cautions project scope crossing ]

validateLane :: Scope -> Result ()
validateLane scope = case selection scope of
  Lane _ -> ensure (not (null (lanesInScope scope))) "scope.parameter" "unsupported-parameter"
    "This instrument does not use the selected parameter. Query the track without a parameter to see its lanes."
  _ -> pure ()

cautions :: Project -> Scope -> [ResolvedNote] -> [Text]
cautions project scope crossing =
  ["Notes crossing an endpoint are read-only. Widen the selection to include their whole duration." | not (null crossing)]
  ++ ["This track is muted or excluded by solo." | trackMute t || (any trackSolo (projectTracks project) && not (trackSolo t))]
  where t = scopeTrack scope

-- | Rehearse a proposal. A draft may omit revision. The returned report
-- includes the request stamped for this exact project and selection.
propose :: Project -> Value -> Either [DomainError] (Compilation,Value)
propose = run Preview

-- | Evaluate again against the latest project. Accept a stamped request
-- or the complete report, in which case its visible diff must also agree.
apply :: Project -> Value -> Either [DomainError] (Compilation,Value)
apply = run Commit

data Stage = Preview | Commit

run :: Stage -> Project -> Value -> Result (Compilation,Value)
run stage project input = do
  req <- parseRequest project input
  let scope = requestScope req
      token = revision project scope
  case (stage,requestRevision req) of
    (Commit,Nothing) -> failure "revision" "missing-revision"
      "First run propose, then pass its report or report.request to apply."
    (_,Just given) -> ensure (given == token) "revision" "revision-conflict"
      "The project or selection changed. Query again and review a fresh proposal."
    _ -> pure ()
  before <- compileProject project
  validateLane scope
  original <- selectPart before scope
  (part,track) <- foldM (step before scope) (original,scopeTrack scope) (zip [0..] (operations req))
  let replace t = if trackId t == trackId track then track else t
      candidate = project {projectClips = writePart original part (projectClips project)
                          ,projectTracks = map replace (projectTracks project)}
  after <- compileProject candidate
  (oldCount,newCount,notes) <- noteChanges scope before after
  let curves = curveChanges before scope track
      changes = notes ++ curves
      warnings = cautions project scope (crossingNotes scope before)
        ++ ["Only the selected occurrences change. Shared patterns, generators and other repeats stay linked." | not (null notes)]
        ++ ["Automation keeps the surrounding curve. Sound tails and effects can extend beyond the selection." | not (null curves)]
      report = object
        ["revision" .= token, "request" .= stampedRequest token req
        ,"beforeCount" .= oldCount, "afterCount" .= newCount
        ,"changes" .= changes, "warnings" .= warnings]
  ensure (not (null changes)) "operations" "no-change" "The operations leave the selected music unchanged."
  case (stage,input) of
    (Commit,Object o) -> when (KeyMap.member "request" o) $
      ensure (report == input) "request" "report-conflict"
        "The report differs from the recomputed proposal. Propose its request again before applying."
    _ -> pure ()
  pure (after,report)

step :: Compilation -> Scope -> (Part,Track) -> (Int,Operation) -> Result (Part,Track)
step compiled scope (part,track) (index,operation) = case result of
  Left issues -> Left [e {errorPath = "operations[" <> display index <> "]." <> errorPath e} | e <- issues]
  Right next -> Right next
  where
    result = case operation of
      Rewrite target change -> (,track) <$> rewrite compiled scope target change part
      Add clip start duration pitch velocity ->
        (,track) <$> insertNote compiled scope clip start duration pitch velocity part
      WriteCurve p points -> (part,) <$> writeCurve compiled scope track p points
