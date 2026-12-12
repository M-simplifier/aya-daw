{-# LANGUAGE OverloadedStrings #-}
module Aya.Edit.Notes
  ( Part, selectPart, rewrite, insertNote, writePart
  , selectedNotes, crossingNotes, omittedNotes, changedIds, describeClips, noteChanges
  ) where

import Aya.Compile
import Aya.Edit.Protocol
import Aya.Project
import Data.Aeson (Value, object, (.=))
import Data.Foldable (traverse_)
import Data.List (find)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Set as Set
import Data.Text (Text)

-- All three states are musically relevant: source only means a rest, played
-- only means an insertion, and an unequal pair means a local override.
data Slot = Slot
  { placement :: Clip, localKey :: Id, sourceNote :: Maybe Note, playedNote :: Maybe Note
  }

type Part = Map.Map Id Slot

placedId :: Clip -> Note -> Id
placedId clip n = Id (unId (clipId clip) <> "/" <> unId (noteId n))

absoluteStart :: Clip -> Note -> Beat
absoluteStart clip n = clipStart clip + noteStart n

selectPart :: Compilation -> Scope -> Result Part
selectPart compiled scope = do
  let part = Map.fromList
        [ (ident,slot)
        | (clip,source) <- clipSources compiled, includesClip scope clip
        , slot <- slots clip source
        , Just n <- [visible slot]
        , inside scope (absoluteStart clip n) (noteDuration n)
        , let ident = placedId clip n, includesId scope ident ]
  case selection scope of
    Notes _ (Just keys) -> case Set.lookupMin (Set.difference keys (Map.keysSet part)) of
      Nothing -> pure part
      Just key -> failure "scope.noteIds" "unknown-note"
        ("Note " <> unId key <> " is missing or crosses the selection. Copy a full ID from query.notes or query.omitted.")
    Lane _ -> pure Map.empty
    _ -> pure part
  where
    visible slot = case playedNote slot of
      Nothing -> sourceNote slot
      active -> active
    slots clip source =
      let edits = Map.fromList [(editKey edit,edit) | edit <- clipEdits clip]
          current n = case Map.lookup (noteId n) edits of
            Just (Omit _) -> Nothing
            Just (Override edited) -> Just edited
            _ -> Just n
      in [Slot clip (noteId n) (Just n) (current n) | n <- source]
         ++ [Slot clip (noteId n) Nothing (Just n) | Inserted n <- clipEdits clip]

omittedNotes :: Project -> Part -> [ResolvedNote]
omittedNotes project part =
  [ ResolvedNote ident (clipTrackId c) (clipId c) (absoluteStart c note)
      (noteDuration note) pitch (frequencyFor (projectTuning project) pitch)
      (noteVelocity note * clipGain c)
  | (ident,Slot c _ (Just note) Nothing) <- Map.toList part
  , let pitch = notePitch note + clipTranspose c ]

changedIds :: Part -> [Id]
changedIds part = [ident | (ident,slot) <- Map.toList part, isJust (playedNote slot)
                   , playedNote slot /= sourceNote slot]

rewrite :: Compilation -> Scope -> Target -> Action -> Part -> Result Part
rewrite compiled scope target action part = do
  ensure (case selection scope of Lane _ -> False; _ -> True)
    "scope.parameter" "scope-violation" "An automation selection cannot edit notes."
  case target of
    One ident -> case Map.lookup ident part of
      Just slot | eligible slot -> do
        newSlot <- update slot
        pure (Map.insert ident newSlot part)
      _ -> failure "id" "unknown-note"
        ("Note " <> unId ident <> " is unavailable for this operation. Use the full resolved ID in the selected range.")
    Selected -> do
      ensure (any eligible part) "scope" "empty-selection"
        "No eligible notes. Check the track, clip, range and notes crossing the endpoints."
      traverse (\slot -> if eligible slot then update slot else pure slot) part
  where
    eligible slot = case action of
      Restore -> playedNote slot /= sourceNote slot
      _ -> isJust (playedNote slot)
    update slot = do
      let clip = placement slot
      proposed <- case action of
        Restore -> pure (sourceNote slot)
        Delete -> pure Nothing
        Modify adjustment -> traverse (perform scope clip adjustment) (playedNote slot)
      traverse_ (checkNote compiled scope clip) proposed
      pure slot {playedNote = proposed}

perform :: Scope -> Clip -> Change -> Note -> Result Note
perform scope clip change n = case change of
  Move amount -> pure (moveTo (start + amount))
  TransposeBy semitones -> pure n {notePitch = notePitch n + semitones}
  InvertAround pivot -> pure n {notePitch = 2 * (pivot - clipTranspose clip) - notePitch n}
  Mirror -> pure (moveTo (first + scopeEnd scope - start - noteDuration n))
  ScaleVelocity factor -> pure n {noteVelocity = noteVelocity n * factor}
  ScaleGate factor -> pure n {noteDuration = noteDuration n * factor}
  ScaleTime factor -> pure (moveTo (first + offset * factor)) {noteDuration = noteDuration n * factor}
  Quantize grid strength ->
    let nearest = fromInteger (round (offset / grid)) * grid
    in pure (moveTo (start + (nearest - offset) * strength))
  Ramp from to ->
    let progress = beats (offset / (scopeEnd scope - first))
    in pure n {noteVelocity = noteVelocity n * (from + (to - from) * progress)}
  SetFields time duration pitch velocity -> do
    v <- maybe (pure (noteVelocity n)) (localVelocity clip) velocity
    pure n { noteStart = maybe (noteStart n) (subtract (clipStart clip)) time
           , noteDuration = fromMaybe (noteDuration n) duration
           , notePitch = maybe (notePitch n) (subtract (clipTranspose clip)) pitch
           , noteVelocity = v }
  where
    first = scopeStart scope
    start = absoluteStart clip n
    offset = start - first
    moveTo t = n {noteStart = t - clipStart clip}

localVelocity :: Clip -> Double -> Result Double
localVelocity c velocity
  | clipGain c == 0 && velocity == 0 = pure 0
  | clipGain c == 0 = failure "velocity" "zero-gain" "This clip has zero gain. Raise the clip gain before setting a nonzero velocity."
  | otherwise = pure (velocity / clipGain c)

checkNote :: Compilation -> Scope -> Clip -> Note -> Result ()
checkNote compiled scope clip n = do
  let start = absoluteStart clip n
      duration = noteDuration n
      ident = unId (placedId clip n)
      pitch = notePitch n + clipTranspose clip
  ensure (inside scope start duration) "duration" "scope-violation"
    (ident <> " would leave the selected range or have non-positive duration.")
  ensure (noteStart n >= 0 && noteStart n + duration <= clipLength clip)
    "clipId" "clip-boundary" (ident <> " would leave its clip.")
  ensure (fitsOccurrenceTime (noteStart n) && fitsOccurrenceTime duration)
    "duration" "edit-precision" "The fraction exceeds the saved edit precision. Use a simpler ratio."
  ensure (frameAt compiled start < frameAt compiled (start + duration))
    "duration" "subsample-note" (ident <> " is shorter than one rendered frame.")
  ensure (noteVelocity n >= 0 && noteVelocity n <= 1 && noteVelocity n * clipGain clip <= 1)
    "velocity" "velocity-range"
    (ident <> " needs a resolved velocity from 0 to " <> display (min 1 (clipGain clip)) <> ".")
  ensure (notePitch n >= 0 && notePitch n <= 127 && pitch >= 0 && pitch <= 127)
    "pitch" "pitch-range" (ident <> " needs pitch in [0,127] both before and after clip transposition.")

insertNote :: Compilation -> Scope -> Maybe Id -> Beat -> Beat -> Double -> Double -> Part -> Result Part
insertNote compiled scope given start duration pitch velocity part = do
  case selection scope of
    Notes _ (Just _) -> denied
    Lane _ -> denied
    _ -> pure ()
  let candidates = [clip | clip <- projectClips (compiledProject compiled), includesClip scope clip
                    , maybe True (==clipId clip) given
                    , start >= clipStart clip, start + duration <= clipStart clip + clipLength clip]
  clip <- case candidates of
    [c] -> pure c
    [] -> failure "clipId" "missing-clip" "Choose a clip on this track containing the whole inserted note."
    _ -> failure "clipId" "ambiguous-clip" "Several clips overlap here. Supply clipId from query.clips."
  v <- localVelocity clip velocity
  let key = freshKey clip part
      n = Note key (start - clipStart clip) duration (pitch - clipTranspose clip) v
  checkNote compiled scope clip n
  pure (Map.insert (placedId clip n) (Slot clip key Nothing (Just n)) part)
  where
    denied = failure "scope" "scope-violation" "Insertion needs a track or clip selection without noteIds or parameter."

freshKey :: Clip -> Part -> Id
freshKey c part = next (0 :: Int)
  where
    reserved = Set.fromList [noteId n | Inserted n <- clipEdits c]
    next i = let key = Id ("+" <> display i)
                 ident = Id (unId (clipId c) <> "/" <> unId key)
             in if Set.member key reserved || Map.member ident part then next (i+1) else key

writePart :: Part -> Part -> [Clip] -> [Clip]
writePart before part = map update
  where
    changes = Map.fromListWith Map.union
      [(clipId (placement slot), Map.singleton (localKey slot) (toEdit slot))
       | (ident,slot) <- Map.toList part
       , (Map.lookup ident before >>= playedNote) /= playedNote slot]
    toEdit slot = case (sourceNote slot,playedNote slot) of
      (original,proposed) | original == proposed -> Nothing
      (Just n,Nothing) -> Just (Omit (noteId n))
      (Nothing,Just n) -> Just (Inserted n)
      (Just _,Just n) -> Just (Override n)
      (Nothing,Nothing) -> Nothing
    update clip = case Map.lookup (clipId clip) changes of
      Nothing -> clip
      Just replacements ->
        let old = Map.fromList [(editKey e,e) | e <- clipEdits clip]
            new = Map.mapMaybe id (Map.union replacements (Map.map Just old))
        in if old == new then clip else clip {clipEdits = Map.elems new}

inPart :: Scope -> ResolvedNote -> Bool
inPart s n = trackId (scopeTrack s) == resolvedTrackId n && includesId s (resolvedNoteId n)
  && case selection s of
    Notes (Just clip) _ -> clip == resolvedClipId n
    _ -> True

selectedNotes :: Scope -> Compilation -> [ResolvedNote]
selectedNotes s c = [n | n <- resolvedNotes (compiledResolved c), inPart s n
  , inside s (resolvedStart n) (resolvedDuration n)]

crossingNotes :: Scope -> Compilation -> [ResolvedNote]
crossingNotes s c = [n | n <- resolvedNotes (compiledResolved c), inPart s n
  , overlaps s (resolvedStart n) (resolvedDuration n), not (inside s (resolvedStart n) (resolvedDuration n))]

describeClips :: Scope -> Compilation -> [Value]
describeClips scope compiled =
  [ object ["id" .= clipId c, "trackId" .= clipTrackId c, "patternId" .= clipPatternId c
    , "start" .= clipStart c, "length" .= clipLength c, "transpose" .= clipTranspose c
    , "gain" .= clipGain c, "cycleLength" .= len, "repeatCount" .= (ceiling (clipLength c / len) :: Integer)
    , "sharedClipCount" .= Map.findWithDefault 0 (clipPatternId c) counts
    , "generated" .= generated, "editCount" .= length (clipEdits c)]
  | c <- projectClips project, includesClip scope c
  , Just len <- [Map.lookup (clipPatternId c) lengths]
  , let generated = isJust (find (\p -> patternId p == clipPatternId c && isJust (patternGenerator p)) (projectPatterns project)) ]
  where
    project = compiledProject compiled
    counts = Map.fromListWith (+) [(clipPatternId c,1::Int) | c <- projectClips project]
    lengths = Map.fromList [(resolvedPatternId p,resolvedPatternLength p) | p <- resolvedPatterns (compiledResolved compiled)]

noteChanges :: Scope -> Compilation -> Compilation -> Result (Int,Int,[Value])
noteChanges scope before after = do
  ensure (outside before == outside after) "scope" "unintended-change"
    "A note outside the selected part changed. The proposal was rejected."
  let index c = Map.fromList [(resolvedNoteId n,n) | n <- selectedNotes scope c]
      old = index before
      new = index after
      change key = case (Map.lookup key old, Map.lookup key new) of
        (a,b) | a == b -> Nothing
        (a,b) -> Just (object ["kind" .= kind a b,"before" .= a,"after" .= b])
      kind Nothing _ = "insert" :: Text
      kind _ Nothing = "delete"
      kind _ _ = "update"
  pure (Map.size old,Map.size new,
        [v | key <- Set.toList (Map.keysSet old <> Map.keysSet new), Just v <- [change key]])
  where
    outside c = [n | n <- resolvedNotes (compiledResolved c)
      , not (inPart scope n && inside scope (resolvedStart n) (resolvedDuration n))]
