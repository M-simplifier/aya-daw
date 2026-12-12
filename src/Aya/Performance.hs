{-# LANGUAGE OverloadedStrings #-}

-- | Each rule reads the same immutable song and event stream. Only the final
-- projection allocates IDs, so layers cannot hear each other's output.
module Aya.Performance
  ( perform, performSchema
  , PerformanceRules(..), Rule(..), Pick(..), Curve(..), Recall(..), Order(..)
  , PerformanceEvents(..), Event(..), EventName(..), EventTime(..)
  , PerformanceReport(..), TimedEvent(..), PlayedNote(..)
  , Phrasing(..), applyPhrasing
  ) where

import Aya.Audio.Types (sampleRate)
import Aya.Compile
import Aya.Conductor qualified as Clock
import Aya.Mix qualified as Mix
import Aya.Performance.Syntax
import Aya.Project
import Control.Monad (forM_, unless, when)
import Data.Aeson (ToJSON(..), object, (.=))
import Data.Function (on)
import Data.Int (Int64)
import Data.List (find, sortOn)
import Data.List.NonEmpty (NonEmpty(..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe)
import Data.Ratio ((%))
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Vector qualified as Vector

-- | Indices always refer to the input array, even for unsorted recordings.
data TimedEvent = TimedEvent
  { inputIndex :: Int, inputFrame :: Int64, inputBeat :: Beat, inputEvent :: Event }
  deriving (Eq, Show)

data PlayedNote = PlayedNote
  { playedRule :: Id, sourceIndex :: Int, triggerIndex :: Int, sourceNoteId :: Id
  , playedTrackId :: Id, playedClipId :: Id, playedNoteId :: Id
  , playedFrame :: Int64, playedEndFrame :: Int64
  , playedPan :: Double, playedPitch :: Double, playedVelocity :: Double
  } deriving (Eq, Show)

data PerformanceReport = PerformanceReport
  { timedEvents :: [TimedEvent], playedNotes :: [PlayedNote]
  , silenceFrame :: Maybe Int64, skippedNotes :: Int
  } deriving (Eq, Show)

instance ToJSON TimedEvent where
  toJSON e = object ["index" .= inputIndex e, "name" .= eventName (inputEvent e),
                     "frame" .= inputFrame e, "beat" .= inputBeat e]

instance ToJSON PlayedNote where
  toJSON n = object
    [ "rule" .= playedRule n, "sourceIndex" .= sourceIndex n, "triggerIndex" .= triggerIndex n
    , "sourceNoteId" .= sourceNoteId n, "trackId" .= playedTrackId n
    , "clipId" .= playedClipId n, "noteId" .= playedNoteId n
    , "frame" .= playedFrame n, "endFrame" .= playedEndFrame n
    , "pan" .= playedPan n, "pitch" .= playedPitch n, "velocity" .= playedVelocity n
    ]

instance ToJSON PerformanceReport where
  toJSON report = object
    [ "sampleRate" .= sampleRate, "events" .= timedEvents report
    , "notes" .= playedNotes report, "silenceFrame" .= silenceFrame report
    , "skippedNotes" .= skippedNotes report
    ]

type Checked a = Either [DomainError] a

-- | Interpret once, keeping source patterns and their links intact.
perform :: Project -> PerformanceRules -> PerformanceEvents -> Checked (Project, PerformanceReport)
perform project score (PerformanceEvents events) = do
  base <- compileProject project
  let clock = compiledTimeline base
      rules = performanceRules score
      endBeat = projectLengthBeats project
      endFrame = frameAt clock endBeat
  capacity "rules" maxRules rules
  capacity "events" maxEvents events
  unless (length rules == Set.size (Set.fromList (map ruleId rules))) $
    reject "rules" "duplicate-rule" "Give each rule a distinct ID."
  parts <- traverse (bindRule base) rules
  let markers = Map.fromList [(Clock.resolvedMarkerName m, Clock.resolvedMarkerBeat m)
                             | m <- Clock.timelineMarkers clock]
  inputs <- sortOn inputFrame <$> traverse (timeEvent clock markers endBeat) (zip [0..] events)
  cut <- resolveSilence (projectSilenceFrame project) (silenceOn score) inputs
  let limit = fromMaybe endFrame cut
      boundary = min endBeat (beat (Clock.frameToBeat clock limit))
      audible = takeWhile ((< limit) . inputFrame) inputs
      candidates = concatMap (interpret audible) parts
  -- Bound before cropping. Large expansions past the end still cost work.
  capacity "rules.expansion" 131072 candidates
  notes <- catMaybes <$> traverse (crop clock limit boundary) candidates
  let lanes = NE.groupBy (on (==) laneKey) (sortOn laneOrder notes)
      prefix = freshPrefix project
  when (length lanes + length (projectTracks project) > Mix.maxMixTracks) $
    reject "rules.pan" "capacity" "Too many tracks. Use a fixed pan per rule or fewer distinct event pans."
  let layers = zipWith (makeLayer clock prefix (projectMixer project)) [0..] lanes
      result = addLayers layers project {projectSilenceFrame = cut}
      played = sortOn playedFrame (concatMap layerNotes layers)
  _ <- compileProject result
  pure (result, PerformanceReport inputs played cut (length candidates - length notes))
  where
    laneKey n = (ruleId (strikeRule n), strikePan n)
    laneOrder n = (laneKey n, noteStart (strikeNote n))

reject :: Text -> Text -> Text -> Checked a
reject path code message = Left (problem path code message)

capacity :: Text -> Int -> [a] -> Checked ()
capacity path limit xs = unless (null (drop limit xs)) $
  reject path "capacity" ("Expected at most " <> shown limit <> " items.")

shown :: Show a => a -> Text
shown = Text.pack . show

checkLabel :: Text -> Text -> Checked ()
checkLabel path label = when (Text.null (Text.strip label) || Text.length label > 96) $
  reject path "name" "Use a nonblank name up to 96 characters."

checkRange :: Text -> Double -> Double -> Double -> Checked ()
checkRange path lo hi x = unless (lo <= x && x <= hi) $
  reject path "range" ("Expected " <> shown lo <> " to " <> shown hi <> ".")

frameAt :: Clock.Timeline -> Beat -> Int64
frameAt clock = fromInteger . Clock.beatToFrame clock . toRational

timeEvent :: Clock.Timeline -> Map.Map Text Rational -> Beat -> (Int,Event) -> Checked TimedEvent
timeEvent clock markers end (i,event) = do
  checkLabel (path <> ".name") (unEventName (eventName event))
  checkRange (path <> ".value") 0 1 (eventValue event)
  forM_ (eventPan event) (checkRange (path <> ".pan") (-1) 1)
  position <- case eventTime event of
    AtFrame f -> do
      when (f < 0 || f > frameAt clock end) outside
      pure (min (toRational end) (Clock.frameToBeat clock f))
    AtSecond s -> do
      when (s < 0 || s > Clock.beatToSeconds clock (toRational end)) outside
      pure (Clock.secondsToBeat clock s)
    AtBeat b -> do
      when (b < 0 || b > end) outside
      pure (toRational b)
    AtMarker marker -> case Map.lookup marker markers of
      Just b -> pure b
      Nothing -> reject (path <> ".marker") "missing-marker" "No such marker in the base song."
  pure (TimedEvent i (fromInteger (Clock.beatToFrame clock position)) (beat position) event)
  where
    path = "events[" <> shown i <> "]"
    outside = reject path "event-time" "Place the event between frame zero and the song end."

resolveSilence :: Maybe Int64 -> Maybe EventName -> [TimedEvent] -> Checked (Maybe Int64)
resolveSilence current Nothing _ = pure current
resolveSilence current (Just name) inputs = do
  checkLabel "silenceOn" (unEventName name)
  case find ((== name) . eventName . inputEvent) inputs of
    Nothing -> reject "silenceOn" "missing-event" "The take has no matching end event."
    Just e -> pure (Just (maybe (inputFrame e) (min (inputFrame e)) current))

-- | One rule's compiled source. The onset index makes each chord an
-- indivisible choice regardless of polyphony or the source's note order.
data Part = Part Rule Track [Note] (Vector.Vector (NonEmpty Note))

bindRule :: Compilation -> Rule -> Checked Part
bindRule base r = do
  checkLabel "rules.id" (unId (ruleId r))
  checkLabel (path <> ".on") (unEventName (ruleOn r))
  checkCurve "transpose" (-96) 96 (ruleTranspose r)
  checkCurve "gain" 0 2 (ruleGain r)
  checkCurve "stretch" 0.0625 16 (ruleStretch r)
  forM_ (rulePan r) (checkCurve "pan" (-1) 1)
  when (ruleDelayBeats r < 0 || ruleDelayBeats r > 4096) $
    reject (path <> ".delayBeats") "range" "Use a delay of 0 to 4096 beats."
  forM_ (ruleRecall r) $ \memory -> do
    checkLabel (path <> ".recall.from") (unEventName (recallFrom memory))
    when (recallLimit memory < 1 || recallLimit memory > maxRecall) $
      reject (path <> ".recall.limit") "range" "Recall 1 to 256 events."
    when (recallFitBeats memory <= 0 || recallFitBeats memory > 4096) $
      reject (path <> ".recall.fitBeats") "range" "Fit the phrase to more than 0 and at most 4096 beats."
  track <- maybe (reject (path <> ".track") "missing-track" "Choose a track in the base song.") pure
    (find ((== ruleTrack r) . trackId) (projectTracks (compiledProject base)))
  phrase <- maybe (reject (path <> ".pattern") "missing-pattern" "Choose a pattern in the base song.") pure
    (find ((== rulePattern r) . resolvedPatternId) (resolvedPatterns (compiledResolved base)))
  let notes = sortOn noteStart (resolvedPatternNotes phrase)
      chords = NE.groupBy (on (==) noteStart) notes
  when (null notes) $
    reject (path <> ".pattern") "empty-pattern" "Choose a pattern with at least one resolved note."
  pure (Part r track notes (Vector.fromList chords))
  where
    path = "rules." <> unId (ruleId r)
    checkCurve field lo hi curve = forM_ (ends curve) (checkRange (path <> "." <> field) lo hi)
    ends (Fixed x) = [x]
    ends (Ramp a b) = [a,b]

-- | An attack carries both clocks. The trigger places it in the song and
-- the source supplies its gesture, which may be from much earlier.
data Strike = Strike
  { strikeRule :: Rule, strikeTrack :: Track, strikePan :: Double
  , strikeSource :: Int, strikeTrigger :: Int, strikeNote :: Note
  }

interpret :: [TimedEvent] -> Part -> [Strike]
interpret inputs part@(Part rule _ _ _) = case ruleRecall rule of
  Nothing -> concat $ zipWith (\ordinal e -> play e ordinal (0,e)) [0..] (filter triggers inputs)
  Just memory -> remember memory [] inputs
  where
    triggers = (== ruleOn rule) . eventName . inputEvent
    play = respond part
    -- Read before writing. A gesture can recall previous gestures of its
    -- own name, but it cannot become its own echo at the same instant.
    remember _ _ [] = []
    remember memory previous (e:rest) =
      let next | eventName (inputEvent e) == recallFrom memory = take (recallLimit memory) (e:previous)
               | otherwise = previous
          now | triggers e = concat (zipWith (play e) [0..] (fit memory previous))
              | otherwise = []
      in now ++ remember memory next rest

-- Preserve the ratios of the actual frame gaps. Reserve one final gap after
-- the last onset so a following phrase can start exactly at fitBeats.
fit :: Recall -> [TimedEvent] -> [(Beat,TimedEvent)]
fit memory newestFirst = case ordered of
  [] -> []
  first:rest ->
    let offset e = abs (inputFrame e - inputFrame first)
        gaps = zipWith (\a b -> offset b - offset a) ordered rest
        spanFrames = sum gaps + foldl' (\lastGap x -> if x > 0 then x else lastGap) 1 gaps
        position e = recallFitBeats memory * beat (toInteger (offset e) % toInteger spanFrames)
    in [(position e,e) | e <- ordered]
  where
    ordered = case recallOrder memory of
      Forward -> reverse newestFirst
      Backward -> newestFirst

-- | A local musical coordinate change. Compose right to left like functions.
-- All four coefficients are exact until application to a v1 note. A shift
-- before a stretch moves with the phrase, a shift afterwards stays fixed.
-- As with 'Note', raw values can be constructed for editing. Use positive
-- stretch and nonnegative gain for playback, then compile the project.
data Phrasing = Phrasing
  { phraseOffset :: Beat
  , phraseStretch :: Rational
  , phraseTranspose :: Rational
  , phraseGain :: Rational
  } deriving (Eq, Show)

instance Semigroup Phrasing where
  after <> before = Phrasing
    { phraseOffset = onset after (phraseOffset before)
    , phraseStretch = phraseStretch after * phraseStretch before
    , phraseTranspose = phraseTranspose after + phraseTranspose before
    , phraseGain = phraseGain after * phraseGain before
    }

instance Monoid Phrasing where
  mempty = Phrasing 0 1 0 1

onset :: Phrasing -> Beat -> Beat
onset p t = phraseOffset p + beat (phraseStretch p) * t

-- | Compose all changes first, then project pitch and velocity to Double once.
applyPhrasing :: Phrasing -> Note -> Note
applyPhrasing p n = n
  { noteStart = onset p (noteStart n)
  , noteDuration = beat (phraseStretch p) * noteDuration n
  , notePitch = fromRational (toRational (notePitch n) + phraseTranspose p)
  , noteVelocity = fromRational (toRational (noteVelocity n) * phraseGain p)
  }

respond :: Part -> TimedEvent -> Int -> (Beat,TimedEvent) -> [Strike]
respond (Part r track notes chords) trigger ordinal (delay,source) =
  [ Strike r track pan (inputIndex source) (inputIndex trigger) (applyPhrasing phrasing n) | n <- chosen ]
  where
    gesture = inputEvent source
    decimal = toRational . fromDecimal
    value = decimal (eventValue gesture)
    sample (Fixed x) = decimal x
    sample (Ramp a b) = (1-value)*decimal a + value*decimal b
    pan = maybe (fromMaybe (trackPan track) (eventPan gesture)) (fromRational . sample) (rulePan r)
    place = mempty {phraseOffset = inputBeat trigger + ruleDelayBeats r + delay}
    express = Phrasing 0 (sample (ruleStretch r)) (sample (ruleTranspose r)) (sample (ruleGain r))
    phrasing = place <> express <> align
    count = Vector.length chords
    (align,chosen) = case rulePick r of
      Phrase -> (mempty,notes)
      ByValue -> chordAt (min (count-1) (floor (value * fromIntegral count)))
      InTurn -> chordAt (mod ordinal count)
    chordAt i = case chords Vector.!? i of
      Just chord@(n :| _) -> (mempty {phraseOffset = negate (noteStart n)}, NE.toList chord)
      Nothing -> (mempty,[])

-- Project v1 saves beats as decimals. Snap both endpoints, never the length
-- independently. At half-sample ties, snap towards the intended frame centre.
crop :: Clock.Timeline -> Int64 -> Beat -> Strike -> Checked (Maybe Strike)
crop clock limit boundary strike
  | start >= boundary || f0 >= limit = pure Nothing
  | f1 <= f0 = reject path "subsample-note" "Increase the note duration or the stretch factor."
  | frameAt clock b0 /= f0 || frameAt clock b1 /= f1 =
      reject path "frame-precision" "Cannot preserve these note boundaries in project v1."
  | b1 - b0 > 1024 = reject path "pattern-length" "A single performed note exceeds 1024 beats."
  | otherwise = do
      checkRange (path <> ".pitch") 0 127 (notePitch n)
      checkRange (path <> ".velocity") 0 1 (noteVelocity n)
      pure (Just strike { strikeNote = n {noteStart = b0, noteDuration = b1 - b0} })
  where
    n = strikeNote strike
    path = "rules." <> unId (ruleId (strikeRule strike)) <> ".events[" <> shown (strikeSource strike) <> "]"
    start = noteStart n
    end = min boundary (start + noteDuration n)
    f0 = frameAt clock start
    f1 = frameAt clock end
    b0 = saved start f0
    b1 = min (beat (floor (toRational boundary * fromInteger grid) % grid)) (saved end f1)
    grid = 1000000000
    nearest b = beat (round (b * fromInteger grid) % grid)
    saved b f =
      let snapped = nearest (toRational b)
      in if frameAt clock snapped == f then snapped else nearest (Clock.frameToBeat clock f)

data Layer = Layer
  { layerTrack :: Track, layerStrip :: Maybe Mix.Strip
  , layerPatterns :: [Pattern], layerClips :: [Clip], layerNotes :: [PlayedNote]
  }

addLayers :: [Layer] -> Project -> Project
addLayers layers p = p
  { projectTracks = projectTracks p ++ map layerTrack layers
  , projectPatterns = projectPatterns p ++ concatMap layerPatterns layers
  , projectClips = projectClips p ++ concatMap layerClips layers
  , projectMixer = mixer {Mix.mixTracks = Mix.mixTracks mixer ++ catMaybes (map layerStrip layers)}
  }
  where mixer = projectMixer p

makeLayer :: Clock.Timeline -> Text -> Mix.Mixer -> Int -> NonEmpty Strike -> Layer
makeLayer clock prefix mixer index lane@(first :| _) =
  Layer track strip patterns clips (concat reports)
  where
    source = strikeTrack first
    name = unId (ruleId (strikeRule first))
    key = prefix <> shown index
    ident = Id key
    track = source
      { trackId = ident, trackName = name <> " / " <> trackName source
      , trackPan = strikePan first
      , trackAutomation = filter ((/= Pan) . automationParameter) (trackAutomation source)
      }
    strip = (\s -> s {Mix.stripId = key}) <$>
      find ((== unId (trackId source)) . Mix.stripId) (Mix.mixTracks mixer)
    (patterns,clips,reports) = unzip3 (zipWith makeClip [0 :: Int ..] (chunks lane))
    makeClip i chunk@(start :| _) =
      let origin = noteStart (strikeNote start)
          duration = maximum (fmap strikeEnd chunk) - origin
          k = key <> "." <> shown i
          pid = Id (k <> ".pattern")
          cid = Id (k <> ".clip")
          assign j s =
            let n = strikeNote s
                nid = Id (k <> "." <> shown j)
                local = n {noteId = nid, noteStart = noteStart n - origin}
                trace = PlayedNote (ruleId (strikeRule s)) (strikeSource s) (strikeTrigger s)
                  (noteId n) ident cid nid (frameAt clock (noteStart n)) (frameAt clock (strikeEnd s))
                  (strikePan s) (notePitch n) (noteVelocity n)
            in (local,trace)
          (notes,traces) = unzip (zipWith assign [0 :: Int ..] (NE.toList chunk))
      in (Pattern pid name duration notes Nothing [], Clip cid ident pid origin duration 0 1, traces)

strikeEnd :: Strike -> Beat
strikeEnd strike = noteStart n + noteDuration n where n = strikeNote strike

-- A song may be longer than a single pattern. Start a new clip when the next
-- whole note would exceed the pattern capacity, preserving overlapping tails.
chunks :: NonEmpty Strike -> [NonEmpty Strike]
chunks (first :| rest) =
  let end = noteStart (strikeNote first) + 1024
      (here,there) = span ((<= end) . strikeEnd) rest
  in (first :| here) : maybe [] chunks (NE.nonEmpty there)

freshPrefix :: Project -> Text
freshPrefix p = choose (0 :: Int)
  where
    identifiers = projectId p : map trackId (projectTracks p) ++ map patternId (projectPatterns p)
      ++ map clipId (projectClips p) ++ map assetId (projectAssets p)
      ++ concatMap (map noteId . patternNotes) (projectPatterns p)
    occupied = Set.fromList (map unId identifiers ++ map Mix.stripId (Mix.mixBuses (projectMixer p)))
    choose i =
      let prefix = "perf." <> shown i <> "."
      in case Set.lookupGE prefix occupied of
        Just key | Text.isPrefixOf prefix key -> choose (i+1)
        _ -> prefix
