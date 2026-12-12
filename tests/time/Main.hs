{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import qualified Aya.Audio.Types as Audio
import Aya.Compile (compileProject, compiledProject, compiledTimeline, compiledResolved, materialize,
                    resolvedNotes, resolvedStart, resolvedDuration)
import Aya.Conductor
import qualified Aya.Edit as Edit
import Aya.EnginePlan (beatFrame, toAudioPlan)
import qualified Aya.Midi as Midi
import qualified Aya.Project as Project
import Control.Monad (unless)
import Data.Aeson (Value(String), eitherDecode, encode, object, toJSON, (.=))
import Data.Aeson.Types (parseEither)
import Data.Binary.Put
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.Either (isLeft)
import qualified Data.List.NonEmpty as NonEmpty
import Data.Ratio ((%))
import qualified Data.Text as Text
import System.Exit (exitFailure)
import Test.QuickCheck

main :: IO ()
main = do
  checks <- sequence
    [ expect "legacy BPM gives the established exact sample offsets" $ do
        timeline <- compileConductor 120 8 emptyConductor
        pure (beatToFrame timeline (1%3) == 8000 && beatToFrame timeline (2%3) == 16000
          && beatToFrame timeline (1%3) == toInteger (beatFrame 120 (Project.beat (1%3))))
    , expect "a note in the second tempo retains its musical beat" $ do
        timeline <- compileConductor 120 8 emptyConductor {conductorTempos=[TempoChange 2 60]}
        pure (beatToSeconds timeline 3 == 2 && secondsToBeat timeline 2 == 3
          && timelineTempos timeline == [(0,120),(2,60)])
    , expect "independent cue times and effective tempos across two anchors" $ do
        timeline <- compileConductor 120 8 pictureConductor
        pure (map (beatToSeconds timeline) [0,2,3,4,5,6,8] == [0,6%5,8%5,2,14%5,18%5,28%5]
          && timelineTempos timeline == [(0,100),(2,150),(4,75),(6,60)])
    , expect "beat-locked and second-locked markers react differently to an edit" $ do
        before <- compileConductor 120 8 pictureConductor
        after <- compileConductor 120 8 pictureConductor {conductorAnchors=[SyncPoint 2 1,SyncPoint 6 (18%5)]}
        pure (timelineMarkers before == [ResolvedMarker "Iris" 2 (6%5),ResolvedMarker "Light" 4 2]
          && timelineMarkers after == [ResolvedMarker "Iris" (32%13) (6%5),ResolvedMarker "Light" 4 (28%15)]
          && map resolvedMarkerFrame (timelineMarkers before) == [57600,96000])
    , expectValue "frame quantization is nearest with ties to even, including negative values" $
        map secondsToFrame [1%96000,3%96000,5%96000,(-3)%96000] == [0,2,2,-2]
    , expect "sampled tempos keep the later boundary on frame collisions and exclude the end" $ do
        let conductor = emptyConductor {conductorTempos=[TempoChange (1%1000000) 90, TempoChange (2%1000000) 60, TempoChange 8 400]}
        timeline <- compileConductor 120 8 conductor
        pure (NonEmpty.toList (timelineFrameTempos timeline) == [(0,60)]
          && timelineTempos timeline == [(0,120),(1%1000000,90),(2%1000000,60),(8,400)])
    , expectValue "invalid rows have precise paths and codes" invalidClocks
    , expectValue "exact decimals and fractions survive conductor JSON" exactJSON
    , expect "project save/reopen preserves its conductor and the sample clock" $ do
        reopened <- either (Left . pure) Right (eitherDecode (encode intervalProject))
        actual <- either (Left . map show) Right (compileProject reopened >>= toAudioPlan)
        expected <- either (Left . map show) Right (compileProject intervalProject >>= toAudioPlan)
        pure (Project.projectConductor reopened == pictureConductor && actual == expected)
    , expectValue "written beats use exact readable decimals and bounded fractions" beatJSON
    , expect "written triplets survive JSON at an independently calculated frame tie" $
        let onset = Project.beat (7%24)
        in savedBeatClock onset 6562
    , expect "legacy decimals keep their original sample positions, including either side of a tie" $
        and <$> sequence
          [ decimalClock "0.2916666666666667" 6563
          , decimalClock "0.291666666666666666" 6562
          ]
    , expect "automation edits preserve fractional points and scope boundaries" exactAutomationEdit
    , expectValue "materializing a transformed pattern checks the file precision bound" materializePrecision
    , expect "the audio plan uses one clock for note endpoints, loop, automation and tempo" audioPlanClock
    , expectValue "the slowest active tempo sets delay capacity" delayCapacityClock
    , expectValue "sample collisions report the affected note, loop or automation" sampleCollisions
    , expect "SMF import retains PPQN positions and exact microsecond tempos" importClock
    , expect "SMF export encodes effective tempos including anchor boundaries" exportClock
    , expect "SMF export reports tempo quantization" quantizedExport
    , expect "SMF assigns a GM program to each new pitched instrument" gmProgramRoundTrip
    ]
  clockLaw <- quickCheckWithResult stdArgs {maxSuccess=400} propClockLaws
  beatLaw <- quickCheckWithResult stdArgs {maxSuccess=400} propBeatRoundTrip
  unless (and checks && all isSuccess [clockLaw,beatLaw]) exitFailure

expect :: Show e => String -> Either e Bool -> IO Bool
expect name result = do
  let passed = either (const False) id result
  putStrLn ((if passed then "PASS " else "FAIL ") ++ name ++ if passed then "" else " " ++ show result)
  pure passed

expectValue :: String -> Bool -> IO Bool
expectValue name passed = expect name (Right passed :: Either () Bool)

pictureConductor :: Conductor
pictureConductor = Conductor
  [TempoChange 4 60]
  [SyncPoint 2 (6%5), SyncPoint 6 (18%5)]
  [Marker "Light" (MarkerBeat 4), Marker "Iris" (MarkerSeconds (6%5))]

invalidClocks :: Bool
invalidClocks = and
  [ fails "tempo" "tempo-range" (compileConductor (0/0) 8 emptyConductor)
  , fails "conductor.tempos[1].beat" "tempo-order" (build emptyConductor {conductorTempos=[TempoChange 4 120,TempoChange 4 90]})
  , fails "conductor.tempos[0].bpm" "tempo-range" (build emptyConductor {conductorTempos=[TempoChange 0 0]})
  , fails "conductor.anchors[0].seconds" "anchor-origin" (build emptyConductor {conductorAnchors=[SyncPoint 0 1]})
  , fails "conductor.anchors[1].seconds" "anchor-time-order" (build emptyConductor {conductorAnchors=[SyncPoint 2 1,SyncPoint 4 1]})
  , fails "conductor.anchors[1].beat" "anchor-order" (build emptyConductor {conductorAnchors=[SyncPoint 2 1,SyncPoint 1 2]})
  , fails "conductor.markers[1].name" "duplicate-marker" (build emptyConductor {conductorMarkers=[Marker "A" (MarkerBeat 1),Marker "A" (MarkerSeconds 1)]})
  , fails "conductor.markers[0].seconds" "outside-song" (build emptyConductor {conductorMarkers=[Marker "A" (MarkerSeconds 5)]})
  , fails "lengthBeats" "timeline-length" (build emptyConductor {conductorAnchors=[SyncPoint 8 14401]})
  ]
  where
    build = compileConductor 120 8
    fails path code = either (any (\e -> conductorErrorPath e == path && conductorErrorCode e == code)) (const False)

exactJSON :: Bool
exactJSON = and
  [ eitherDecode (encode precise) == Right precise
  , all (\r -> (eitherDecode (encode (timeRationalJSON r)) >>= parseEither (parseTimeRational "test")) == Right r)
      [1%3, (-7)%9, 3%5, 1 % 10^(24 :: Int), (-1) * 10^(42 :: Int)]
  , isLeft (eitherDecode "{\"markers\":[{\"name\":\"A\",\"beat\":0,\"seconds\":0}]}" :: Either String Conductor)
  , isLeft (eitherDecode "{\"tempos\":[{\"beat\":\"1/0\",\"bpm\":120}]}" :: Either String Conductor)
  , isLeft (eitherDecode "{\"anchors\":[{\"beat\":1e100000,\"seconds\":1}]}" :: Either String Conductor)
  , eitherDecode "{}" == Right emptyConductor
  ]
  where precise = Conductor [TempoChange (1%3) (60000000%500001)] [SyncPoint (4%3) (7%11)] []

beatJSON :: Bool
beatJSON = and
  [ toJSON (Project.beat (7%24)) == String "7/24"
  , toJSON (Project.beat (1%8)) == toJSON (0.125 :: Double)
  , eitherDecode "\"-14/48\"" == Right (Project.beat ((-7)%24))
  , eitherDecode "0.123456789012345678901234" == Right (Project.beat (123456789012345678901234%10^(24 :: Int)))
  , map roundTrip [1%10^(24 :: Int), 1%10^(1023 :: Int), 10^(1023 :: Int)] == [True,True,True]
  , all badBeat ["\"1/0\"","\"1/-2\"","\"1/2/3\"","\" /2\"","\"1.5/2\"","true","null",
                 "1e1000000","1e-1000000",encode (String (Text.replicate 1025 "1" <> "/2"))]
  ]
  where
    roundTrip value = let written = Project.beat value in eitherDecode (encode written) == Right written
    badBeat input = isLeft (eitherDecode input :: Either String Project.Beat)

propBeatRoundTrip :: Property
propBeatRoundTrip =
  forAll (chooseInteger (-10^(15 :: Int),10^(15 :: Int))) $ \n ->
  forAll (oneof [chooseInteger (1,1000000), ((10 :: Integer) ^) <$> chooseInt (0,32)]) $ \d ->
    let written = Project.beat (n%d)
    in counterexample (show (encode written)) (eitherDecode (encode written) === Right written)

decimalClock :: LBS.ByteString -> Integer -> Either [String] Bool
decimalClock source expectedFrame = do
  written <- either (Left . pure) Right (eitherDecode source)
  savedBeatClock written expectedFrame

beatFixture :: Project.Beat -> Project.Project
beatFixture onset = Project.emptyProject
  { Project.projectTempo = 128
  , Project.projectLengthBeats = Project.beat (5%3)
  , Project.projectLoop = Project.Loop True onset (Project.beat (11%12))
  , Project.projectTracks = [track]
  , Project.projectPatterns = [patternValue]
  , Project.projectClips = [placement 0, (placement (Project.beat (5%6)))
      {Project.clipId = Project.Id "beat-copy", Project.clipEdits =
        [Project.Inserted (Project.Note (Project.Id "+1") (Project.beat (7%24)) (Project.beat (1%12)) 67 0.4)]}]
  }
  where
    track = (Project.defaultTrack (Project.Id "beat-track") "Clock" Project.Bell)
      { Project.trackAutomation = [Project.Automation Project.Gain [Project.Point onset 0.5]] }
    patternValue = Project.Pattern (Project.Id "beat-pattern") "Pulse" (Project.beat (2%3))
      [Project.Note (Project.Id "beat-note") onset 0.125 60 0.6] Nothing []
    placement start = Project.Clip (Project.Id "beat-clip") (Project.trackId track)
      (Project.patternId patternValue) start (Project.patternLength patternValue) 0 1

savedBeatClock :: Project.Beat -> Integer -> Either [String] Bool
savedBeatClock onset expectedFrame = do
  let written = beatFixture onset
      planOf = either (Left . map show) Right . (>>= toAudioPlan) . compileProject
  reopened <- either (Left . pure) Right (eitherDecode (encode written))
  before <- planOf written
  after <- planOf reopened
  -- At 128 BPM one beat is 22,500 samples. 7/24 lands at 6,562.5.
  let frame = fromInteger expectedFrame
  pure (reopened == written && before == after && Audio.planLengthFrames after == 37500
    && take 1 (map Audio.noteStartFrame (Audio.planNotes after)) == [frame]
    && Audio.planLoop after == Just (frame,20625)
    && concatMap Audio.trackAutomation (Audio.planTracks after) == [Audio.Automation Audio.Gain [(frame,0.5)]])

exactAutomationEdit :: Either [String] Bool
exactAutomationEdit = do
  let original = beatFixture (Project.beat (7%24))
      request = object
        [ "scope" .= object ["trackId" .= String "beat-track", "start" .= String "7/24", "end" .= String "11/12",
                            "parameter" .= Project.Gain]
        , "operations" .= [object ["op" .= String "automation", "parameter" .= Project.Gain,
                                   "points" .= [Project.Point (Project.beat (1%3)) 0.8]]] ]
      expected = Audio.Automation Audio.Gain [(6562,0.5),(7500,0.8),(20625,0.5)]
      checked outcome = either (Left . map show) Right outcome
  (proposed,report) <- checked (Edit.propose original request)
  (applied,_) <- checked (Edit.apply original report)
  saved <- either (Left . pure) Right (eitherDecode (encode (compiledProject applied)))
  plan <- checked (compileProject saved >>= toAudioPlan)
  pure (compiledProject proposed == saved && concatMap Audio.trackAutomation (Audio.planTracks plan) == [expected])

materializePrecision :: Bool
materializePrecision =
  either (const False) (const True) (compileProject project)
    && isSpecificError "beat-precision" (materialize project (Project.Id "picture-pattern"))
  where
    tiny = Project.beat (1%10^(1023 :: Int))
    prepare patternValue = patternValue
      { Project.patternNotes =
          [ note {Project.noteStart = tiny, Project.noteDuration = 0.5}
          | note <- Project.patternNotes patternValue ]
      , Project.patternTransforms = [Project.Transform Project.Stretch 1.1] }
    project = intervalProject {Project.projectPatterns = map prepare (Project.projectPatterns intervalProject)}

intervalProject :: Project.Project
intervalProject = Project.emptyProject
  { Project.projectTempo = 120
  , Project.projectLengthBeats = 8
  , Project.projectLoop = Project.Loop True 2 6
  , Project.projectConductor = pictureConductor
  , Project.projectTracks = [track]
  , Project.projectPatterns = [patternValue]
  , Project.projectClips = [Project.Clip (Project.Id "picture-clip") (Project.trackId track) (Project.patternId patternValue) 0 8 0 1]
  }
  where
    track = (Project.defaultTrack (Project.Id "picture-track") "Iris" Project.Bell)
      {Project.trackAutomation=[Project.Automation Project.Gain [Project.Point 2 0.4,Project.Point 4 0.8]]}
    patternValue = Project.Pattern (Project.Id "picture-pattern") "Light" 8 [Project.Note (Project.Id "picture-note") 3 2 60 0.6] Nothing []

audioPlanClock :: Either [Project.DomainError] Bool
audioPlanClock = do
  plan <- compileProject intervalProject >>= toAudioPlan
  pure (Audio.planLengthFrames plan == 268800
    && Audio.planLoop plan == Just (57600,172800)
    && Audio.planTempo plan == 100
    && Audio.planTempoEvents plan == [(57600,150),(96000,75),(172800,60)]
    && map (\n -> (Audio.noteStartFrame n,Audio.noteDurationFrames n)) (Audio.planNotes plan) == [(76800,57600)]
    && concatMap Audio.trackAutomation (Audio.planTracks plan) == [Audio.Automation Audio.Gain [(57600,0.4),(96000,0.8)]])

delayCapacityClock :: Bool
delayCapacityClock =
  let longDelay track = track {Project.trackPatch=(Project.trackPatch track) {Project.patchDelayBeats=8}}
      slow = intervalProject {Project.projectTracks=map longDelay (Project.projectTracks intervalProject)}
      fast = slow {Project.projectTempo=60, Project.projectConductor=emptyConductor {conductorTempos=[TempoChange 0 240]}}
  in isSpecificError "delay-capacity" (compileProject slow) && either (const False) (const True) (compileProject fast >>= toAudioPlan)

sampleCollisions :: Bool
sampleCollisions = and
  [ fails "subsample-note" (base {Project.projectPatterns=map tinyPattern (Project.projectPatterns base)})
  , fails "subsample-loop" (base {Project.projectLoop=Project.Loop True (at 3) (at 5)})
  , fails "subsample-automation" (base {Project.projectTracks=map tinyLane (Project.projectTracks base)})
  ]
  where
    base = intervalProject {Project.projectConductor=emptyConductor}
    -- 120 BPM gives 24,000 frames per beat. At 1.5 and 2.5 both endpoints round to frame 2.
    at num = Project.beat (num%48000)
    tinyPattern p = p {Project.patternNotes=[n {Project.noteStart=at 3,Project.noteDuration=at 2} | n <- Project.patternNotes p]}
    tinyLane t = t {Project.trackAutomation=[Project.Automation Project.Gain [Project.Point (at 3) 0.4,Project.Point (at 5) 0.8]]}
    fails code = isSpecificError code . (>>= toAudioPlan) . compileProject

isSpecificError :: Text.Text -> Either [Project.DomainError] value -> Bool
isSpecificError code = either (any ((==code) . Project.errorCode)) (const False)

importClock :: Either [Project.DomainError] Bool
importClock = do
  (project,_) <- Midi.importMidi "PPQN fixture" midiFixture
  reopened <- either (Left . Project.problem "midi" "project-roundtrip" . Text.pack) Right
    (eitherDecode (encode project))
  compilation <- compileProject reopened
  let timeline = compiledTimeline compilation
      notes = resolvedNotes (compiledResolved compilation)
  plan <- toAudioPlan compilation
  pure (reopened == project && map resolvedStart notes == [Project.beat (1%3)]
    && map resolvedDuration notes == [1]
    && timelineTempos timeline == [(0,60000000%500001),(1,80)]
    && beatToSeconds timeline (4%3) == 750001%1000000
    && map (\n -> (Audio.noteStartFrame n,Audio.noteDurationFrames n)) (Audio.planNotes plan) == [(8000,28000)])

exportClock :: Either [Project.DomainError] Bool
exportClock = do
  compiled <- compileProject intervalProject
  (midi,_) <- Midi.exportMidi compiled
  (reopened,_) <- Midi.importMidi "Cue export" midi
  reopenedCompilation <- compileProject reopened
  let timeline = compiledTimeline reopenedCompilation
  pure (all (`BS.isInfixOf` midi) [BS.pack [0xff,0x51,0x03,0x09,0x27,0xc0], BS.pack [0xff,0x51,0x03,0x06,0x1a,0x80]]
    && timelineTempos timeline == [(0,100),(2,150),(4,75),(6,60)]
    && map (beatToFrame timeline) [0,2,4,6,8] == [0,57600,96000,172800,268800])

quantizedExport :: Either [Project.DomainError] Bool
quantizedExport = do
  compiled <- compileProject intervalProject {Project.projectConductor=emptyConductor {conductorTempos=[TempoChange (1%7) 131]}}
  (_,warnings) <- Midi.exportMidi compiled
  pure (any (Text.isInfixOf "マイクロ秒単位") warnings)

gmProgramRoundTrip :: Either [Project.DomainError] Bool
gmProgramRoundTrip = and <$> traverse exchange [Project.Choir,Project.Bowed,Project.Glass]
  where
    exchange instrument = do
      let project = intervalProject
            {Project.projectTracks=[t {Project.trackInstrument=instrument} | t <- Project.projectTracks intervalProject]}
      (midi,_) <- compileProject project >>= Midi.exportMidi
      (reopened,_) <- Midi.importMidi "GM exchange" midi
      pure (map Project.trackInstrument (Project.projectTracks reopened) == [instrument])

midiFixture :: BS.ByteString
midiFixture = LBS.toStrict $ runPut $ do
  putByteString "MThd"
  putWord32be 6
  putWord16be 0
  putWord16be 1
  putWord16be 480
  putByteString "MTrk"
  putWord32be (fromIntegral (BS.length trackBytes))
  putByteString trackBytes
  where
    trackBytes = BS.pack
      [ 0,0xff,0x51,3,0x07,0xa1,0x21 -- 500001 μs/qn
      , 0x81,0x20,0x90,60,100        -- note on at 160
      , 0x82,0x40,0xff,0x51,3,0x0b,0x71,0xb0 -- 750000 μs/qn at 480
      , 0x81,0x20,0x80,60,0          -- note off at 640
      , 0x82,0x40,0xff,0x2f,0        -- end at 960
      ]

propClockLaws :: Property
propClockLaws = forAll (chooseInteger (-1000,2400)) $ \n ->
  forAll (chooseInteger (70,200)) $ \middleBpm ->
  forAll (chooseInteger (7,20)) $ \firstAnchor ->
  forAll (chooseInteger (10,35)) $ \anchorGap ->
    let conductor = Conductor [TempoChange 2 91,TempoChange 7 (fromInteger middleBpm),TempoChange 11 151]
          [SyncPoint 4 (firstAnchor%10),SyncPoint 12 ((firstAnchor+anchorGap)%10)] []
        b = n%97
        s = n%127
    in case compileConductor 120 16 conductor of
      Left errors -> counterexample (show errors) False
      Right timeline ->
        let at = beatToSeconds timeline b
            frame = beatToFrame timeline b
        in conjoin
          [ secondsToBeat timeline at === b
          , beatToSeconds timeline (secondsToBeat timeline s) === s
          , property (at < beatToSeconds timeline (b+1%1000))
          , property (abs (frameToSeconds frame - at) <= 1%96000)
          , beatToFrame timeline (frameToBeat timeline frame) === frame
          ]
