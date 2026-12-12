{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Aya.Compile
import Aya.Conductor qualified as Clock
import Aya.Mix qualified as Mix
import Aya.Performance
import Aya.Project
import Control.Monad (forM_, unless)
import Data.Aeson (eitherDecode, encode)
import Data.Either (isLeft)
import Data.List (sort)
import Data.Ratio ((%))

check :: String -> Bool -> IO ()
check label ok = unless ok (fail label)

accept :: Show e => Either e a -> IO a
accept = either (fail . show) pure

song :: Project
song = emptyProject
  { projectTempo = 120, projectLengthBeats = 96
  , projectTracks = [(defaultTrack (Id "voice") "Voice" Bell)
      {trackAutomation = [Automation Pan [Point 0 0.6], Automation Gain [Point 0 0.42]]}]
  , projectPatterns =
      [ Pattern (Id "palette") "Keys" 4
          [ Note (Id "last") 3 1 67 0.8
          , Note (Id "perf.0.0") 0 1 60.25 0.6
          , Note (Id "third") 1 1 65 0.7
          , Note (Id "second") 1 1 62 0.5
          ] Nothing [Transform Transpose 1]
      , Pattern (Id "pulse") "Gates" 4 [] (Just (Generator Euclid 4 2 0 48 1 0.5 3 [0] 0.6)) []
      ]
  , projectClips = [Clip (Id "existing") (Id "voice") (Id "pulse") 0 4 0 1]
  , projectMixer = Mix.Mixer [(Mix.defaultStrip "voice") {Mix.stripOutput = "room"}]
      [Mix.defaultStrip "room"] []
  , projectConductor = Clock.emptyConductor
      {Clock.conductorMarkers = [Clock.Marker "stop" (Clock.MarkerSeconds (201 % 5))]}
  }

touch, sing, stop :: EventName
touch = EventName "touch"
sing = EventName "sing"
stop = EventName "end"

direct, recall :: Rule
direct = Rule (Id "drop") touch (Id "voice") (Id "palette") ByValue 0
  (Fixed 0) (Fixed 1) (Fixed 1) Nothing Nothing
recall = direct {ruleId = Id "theme", ruleOn = sing, rulePan = Just (Fixed 0)
                ,ruleRecall = Just (Recall touch 3 5 Forward)}

tomorrow :: PerformanceEvents
tomorrow = PerformanceEvents
  [ Event sing (AtBeat 8) 1 Nothing
  , Event touch (AtFrame 12000) 0 (Just (-1))
  , Event touch (AtBeat 1) 0.5 (Just 1)
  , Event touch (AtBeat 2) 1 Nothing
  , Event touch (AtBeat 9) 0 Nothing
  , Event stop (AtMarker "stop") 1 Nothing
  ]

main :: IO ()
main = do
  let both = PerformanceRules [direct,recall] (Just stop)
      play rs = perform song (PerformanceRules rs Nothing) tomorrow
      theme = filter ((== ruleId recall) . playedRule) . playedNotes
  (out,report) <- accept (perform song both tomorrow)
  check "deterministic" (perform song both tomorrow == Right (out,report))
  check "source patterns, track controls and links survive" $
    take 2 (projectPatterns out) == projectPatterns song
      && take 1 (projectTracks out) == projectTracks song
      && take 1 (projectClips out) == projectClips song
  check "each rule/pan pair owns a lane" $
    length (projectTracks out) == 5 &&
    all ((== [Automation Gain [Point 0 0.42]]) . trackAutomation) (drop 1 (projectTracks out))
  check "route inherited from instrument" $
    map Mix.stripOutput (Mix.mixTracks (projectMixer out)) == replicate 5 "room"
  check "a reserved-looking ID in the base is safe" $
    all ((/= Id "perf.0.0") . playedTrackId) (playedNotes report)
  check "fractional pitch, simultaneous chords, no future input" $
    map playedPitch (theme report) == [61.25,66,63,68]
  -- Gaps 12,000 : 24,000 frames. Fit to 5 beats by repeating the last
  -- gap once. At 120 BPM this gives onsets at beats 8, 9 and 11.
  check "timing, source event, trigger event" $
    map (\n -> (playedFrame n,sourceIndex n,triggerIndex n)) (theme report) ==
      [(192000,1,0),(216000,2,0),(216000,2,0),(264000,3,0)]
  check "named marker" (silenceFrame report == Just 1929600 && projectSilenceFrame out == Just 1929600)
  check "codecs" (eitherDecode (encode both) == Right both && eitherDecode (encode tomorrow) == Right tomorrow)
  check "saved output reopens" (eitherDecode (encode out) == Right out)
  _ <- accept (compileProject out)
  (_,solo) <- accept (play [recall])
  (_,swapped) <- accept (play [recall,direct])
  check "another layer cannot feed or perturb this one" $
    map playedPitch (theme solo) == map playedPitch (theme report) && playedNotes swapped == playedNotes report
  (_,reverseReport) <- accept (play [recall {ruleRecall = Just (Recall touch 2 4 Backward)}])
  check "last two gestures in reverse, chord kept intact" $
    map playedPitch (playedNotes reverseReport) == [68,66,63]
  (_,cycled) <- accept (play [direct {rulePick = InTurn}])
  check "chronological groups cycle, never split a chord" $
    map playedPitch (playedNotes cycled) == [61.25,66,63,68,61.25]
  (_,gated) <- accept (play [direct {rulePattern = Id "pulse", rulePick = Phrase, ruleStretch = Fixed 0.5}])
  check "generated phrase scaled about each trigger" $
    map playedFrame (filter ((== 1) . sourceIndex) (playedNotes gated)) == [12000,36000]
  phrasingLaws
  timings
  causality
  failures
  putStrLn "Performance tests passed."

phrasingLaws :: IO ()
phrasingLaws = do
  let shift = Phrasing 1 1 0 1
      speed = Phrasing 0 (1%2) 12 (1%2)
      note = Note (Id "test") 2 1 60 0.75
      changes = [Phrasing (beat (i%3)) (j%7) (i%11) (j%4) | i <- [-1,0,1], j <- [1,2,3]]
  check "move the phrase after compression" $
    applyPhrasing (shift <> speed) note == Note (Id "test") 2 0.5 72 0.375
  check "compress the leading rest too" (noteStart (applyPhrasing (speed <> shift) note) == 1.5)
  forM_ changes $ \a -> do
    check "identity" (mempty <> a == a && a <> mempty == a)
    forM_ changes $ \b -> forM_ changes $ \c ->
      check "associativity before projection" ((a <> b) <> c == a <> (b <> c))

timings :: IO ()
timings = do
  let variable = song {projectConductor = Clock.Conductor [Clock.TempoChange 40 97]
        [Clock.SyncPoint 2 (6%5),Clock.SyncPoint 30 (76%5)] []}
      cases = [0,1,2,3,57599,57600,57601,729599,729600,729601,1500000,1929600]
      inputs = PerformanceEvents [Event touch (AtFrame f) 0 Nothing | f <- cases]
      one = PerformanceRules [direct] Nothing
  (result,report) <- accept (perform variable one inputs)
  check "frame through anchors and tempo changes" (map playedFrame (playedNotes report) == cases)
  stored <- accept (eitherDecode (encode result))
  compilation <- accept (compileProject stored)
  let frames = [Clock.beatToFrame (compiledTimeline compilation) (toRational (resolvedStart n))
               | n <- resolvedNotes (compiledResolved compilation), resolvedTrackId n /= Id "voice"]
  check "saved notes supply the documented frames" (frames == map toInteger cases)
  forM_ [30,87.125,120,299.75] $ \bpm -> do
    let base = song {projectTempo = bpm, projectConductor = Clock.emptyConductor}
        positions = [i*37+1 | i <- [0..64]]
        takeA = PerformanceEvents [Event touch (AtFrame f) 0 Nothing | f <- positions]
        takeB = PerformanceEvents [Event touch (AtSecond (toInteger f % 48000)) 0 Nothing | f <- positions]
    a <- accept (perform base one takeA)
    b <- accept (perform base one takeB)
    check "frames and seconds have the same musical action" (fst a == fst b)
    check "adjacent decimal boundaries survive a save" (eitherDecode (encode (fst a)) == Right (fst a))
    (_,grid) <- accept (perform base one (PerformanceEvents [Event touch (AtBeat (1/3)) 0 Nothing]))
    check "an authored beat keeps its exact phase" (map inputBeat (timedEvents grid) == [1/3])

causality :: IO ()
causality = do
  let emit e = Event e (AtFrame 11) 0 Nothing
      run xs = accept (perform song (PerformanceRules [recall] Nothing) (PerformanceEvents xs))
  (_,before) <- run [emit touch,emit sing]
  (_,after) <- run [emit sing,emit touch]
  check "first read, then record, even in one frame" $
    map playedFrame (playedNotes before) == [11] && null (playedNotes after)
  let cut = PerformanceRules [direct] (Just stop)
      recording = PerformanceEvents [emit touch, Event stop (AtFrame 12) 1 Nothing, Event touch (AtFrame 12) 0 Nothing]
  (project,report) <- accept (perform song cut recording)
  check "one frame survives, half-open end is silent" $
    [(playedFrame n,playedEndFrame n) | n <- playedNotes report] == [(11,12)]
  check "cut extends to the whole project" (projectSilenceFrame project == Just 12)
  (_,earlier) <- accept (perform song {projectSilenceFrame = Just 5} cut recording)
  check "never re-open an earlier cut" (silenceFrame earlier == Just 5 && null (playedNotes earlier))
  (_,sameName) <- accept (perform song (PerformanceRules [recall {ruleOn = touch}] Nothing)
    (PerformanceEvents (replicate 3 (emit touch))))
  check "coincident self-recall uses the strict prefix" $
    sort [(triggerIndex n,sourceIndex n) | n <- playedNotes sameName] == [(1,0),(2,0),(2,1)]

failures :: IO ()
failures = do
  let reject code rules events = case perform song rules events of
        Left errors -> check "domain error" (any ((==code) . errorCode) errors)
        Right _ -> fail "Expected a validation failure"
      with rule = PerformanceRules [rule] Nothing
      input time = PerformanceEvents [Event touch time 1 Nothing]
  reject "missing-track" (with direct {ruleTrack = Id "unknown"}) tomorrow
  reject "missing-pattern" (with direct {rulePattern = Id "unknown"}) tomorrow
  reject "duplicate-rule" (PerformanceRules [direct,direct] Nothing) tomorrow
  reject "range" (with recall {ruleGain = Fixed (0/0)}) tomorrow
  reject "range" (with direct {ruleStretch = Fixed 0}) tomorrow
  reject "range" (with direct {ruleTranspose = Fixed 90}) tomorrow
  reject "missing-event" (PerformanceRules [] (Just sing)) (input (AtBeat 0))
  reject "event-time" (with direct) (input (AtSecond ((-1)%960000)))
  reject "event-time" (with direct) (input (AtBeat 97))
  reject "missing-marker" (with direct) (input (AtMarker "unknown"))
  reject "capacity" (with direct) (PerformanceEvents (replicate 32769 (Event touch (AtBeat 1) 1 Nothing)))
  forM_ ["{\"name\":\"a\",\"frame\":1,\"beat\":0}", "{\"name\":\"a\",\"second\":null}",
         "{\"name\":\"a\",\"frame\":1.5}", "{\"name\":\"a\",\"beat\":\"1/0\"}",
         "{\"name\":\"a\",\"beat\":0,\"pann\":1}"] $ \json ->
    check "reject ambiguous or invalid event" (isLeft (eitherDecode json :: Either String Event))
