{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Audio.Diagnostics (kernelChecks, deviceReferenceProbe) where

import Aya.Audio.Types
import Aya.Audio.Plan
import Aya.Audio.Kernel
import Aya.Audio.Reference
import Aya.Audio.Stream
import Aya.Audio.Layout (sharedTrackCount, sharedBusCount, sharedTrackPeaks, sharedBusPeaks)
import qualified Aya.Audio.Mix as Mix
import qualified Aya.Audio.Native as Native
import Aya.Audio.Wave
import Control.Concurrent (runInBoundThread)
import Control.Exception (bracket,finally)
import Control.Monad (forM_,when,unless)
import Data.Int (Int32)
import Data.List (subsequences)
import Data.IORef (newIORef, modifyIORef', readIORef)
import qualified Data.ByteString as ByteString
import qualified Data.ByteString.Builder as Builder
import qualified Data.ByteString.Lazy as Lazy
import Data.Word (Word8)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector.Storable as Vector
import Foreign (Ptr, mallocBytes, mallocArray, free, plusPtr, peekArray, peekElemOff, peekByteOff, nullPtr, alloca, peek, fillBytes, copyBytes)
import GHC.Conc (getAllocationCounter)
import System.FilePath ((</>))
import System.IO (withBinaryFile,IOMode(WriteMode))

withPlan :: AudioPlan -> (Ptr Word8 -> IO a) -> IO a
withPlan source action = case preparePlan source of
  Left failure -> fail (show failure)
  Right prepared -> bracket (mallocBytes (preparedBytes prepared)) free $ \plan -> do
    writePlan plan prepared
    valid <- checkFlatPlan plan
    assert "serialized plan dimensions admitted by worker" valid
    action plan

assert :: String -> Bool -> IO ()
assert name condition = unless condition (fail ("Audio assertion: " ++ name))

fixtureTrack :: AudioTrack
fixtureTrack = AudioTrack "voice" Lead 0.5 0 False (defaultPatch {patchAttack=1,patchRelease=0.2,patchDelaySend=0}) Nothing []

fixtureNote :: AudioNote
fixtureNote = AudioNote "held" "voice" 0 24000 220.125 0.6

fixturePlan :: AudioPlan
fixturePlan = AudioPlan 120 48000 0.1 Nothing [fixtureTrack] [fixtureNote] []

kernelChecks :: IO Text
kernelChecks = do
  withPlan fixturePlan $ \original -> bracket (mallocArray (48000*2)) free $ \buffer -> do
    let snapshot runtime = voiceSnapshot runtime (stableId "held") >>= maybe (fail "Expected a sounding note") pure
        render runtime plan count = processBlock runtime plan buffer count
        start runtime = installPlan runtime original >> applyCommand runtime original 1 0 0 0 0 0 >> render runtime original 512
    withRuntime $ \runtime -> do
      start runtime
      before <- snapshot runtime
      withPlan (fixturePlan {planNotes=[fixtureNote {noteFrequency=223.333333333}]}) $ \pitched -> do
        installPlan runtime pitched
        after <- snapshot runtime
        assert "pitch edit retains exact phase/age/filter lifetime" (snapshotPhase before == snapshotPhase after && snapshotAge before == snapshotAge after && snapshotEnvelope before == snapshotEnvelope after)
        render runtime pitched 16
        evolved <- snapshot runtime
        let frequencies = drop 1 (scanl (\frequency _ -> frequency+0.003*(223.333333333-frequency)) (snapshotFrequency before) [1::Int ..16])
            expectedPhase = snapshotPhase before+sum frequencies/fromIntegral sampleRate
        assert "fractional Hz phase follows independent smoothed recurrence" (abs (snapshotPhase evolved-(expectedPhase-fromIntegral (floor expectedPhase :: Int))) < 1e-12)
    withRuntime $ \runtime -> do
      start runtime
      withPlan (fixturePlan {planNotes=[fixtureNote {noteStartFrame=12000,noteDurationFrames=12000}]}) $ \moved -> do
        installPlan runtime moved
        after <- snapshot runtime
        assert "moving a held note into the future releases old onset" (snapshotReleaseAge after == 0)
        assert "fault retaining old gate is rejected" (not (snapshotReleaseAge after < 0))
        render runtime moved 11000
        absent <- voiceSnapshot runtime (stableId "held")
        assert "old onset has ended before future onset" (absent == Nothing)
        render runtime moved 489
        future <- snapshot runtime
        assert "moved note retriggers at exact future onset" (snapshotAge future == 1)
    withRuntime $ \runtime -> do
      start runtime
      withPlan (fixturePlan {planNotes=[fixtureNote {noteDurationFrames=700}]}) $ \shortened -> do
        installPlan runtime shortened
        after <- snapshot runtime
        assert "shortened live note uses new end, not old duration" (snapshotGate after == 700)
        render runtime shortened 200
        releasing <- snapshot runtime
        assert "shortened gate reached" (snapshotAge releasing > snapshotGate releasing)
      withPlan (fixturePlan {planNotes=[]}) $ \deleted -> do
        installPlan runtime deleted
        after <- snapshot runtime
        assert "deleting a live note begins release" (snapshotReleaseAge after == 0)
    withRuntime $ \runtime -> do
      installPlan runtime original
      applyCommand runtime original 8 (stableId "voice") 220.125 0.7 0 (stableId "key")
      render runtime original 2400
      before <- voiceSnapshot runtime (stableId "key") >>= maybe (fail "Missing audition") pure
      applyCommand runtime original 9 0 0 0 0 (stableId "key")
      render runtime original 1200
      after <- voiceSnapshot runtime (stableId "key") >>= maybe (fail "Missing release") pure
      let expected = snapshotEnvelope before*(1-1199/9600)
      assert "early keyup freezes attack level then releases" (snapshotEnvelope after < snapshotEnvelope before && abs (snapshotEnvelope after-expected) < 1e-12)
      lastLeft <- peekElemOff buffer (1199*2)
      applyCommand runtime original 6 0 0 0 0 0
      render runtime original 128
      firstLeft <- peekElemOff buffer 0
      endLeft <- peekElemOff buffer 254
      assert "panic fades last output without a discontinuous zero" (abs (firstLeft-lastLeft) <= abs lastLeft/127+1e-9 && endLeft == (0::Float))
    withRuntime $ \runtime -> do
      start runtime
      applyCommand runtime original 4 0 12000 0 0 0
      after <- snapshot runtime
      assert "seek resets and chases interval age" (snapshotAge after == 12000)
      withPlan (fixturePlan {planLoop=Just (480,960)}) $ \looped -> do
        installPlan runtime looped
        applyCommand runtime looped 4 0 800 0 0 0
        render runtime looped 400
        frame <- runtimePosition runtime
        assert "loop performs exact reset/chase at boundary" (frame == 720)
    withRuntime $ \runtime -> do
      start runtime
      render runtime original 32
      allocationBefore <- getAllocationCounter
      render runtime original 4800
      allocationAfter <- getAllocationCounter
      putStrLn ("steady_4800_frame_allocation_bytes=" ++ show (allocationBefore-allocationAfter))
      assert "steady sample path has only a bounded block entry allocation" (allocationBefore-allocationAfter <= 512)
  let duplicate = fixturePlan {planTracks=[fixtureTrack,fixtureTrack]}
      oversized = fixturePlan {planNotes=[fixtureNote {noteId=Text.pack (show index)} | index <- [1::Int ..257]]}
  assert "duplicate identities rejected" (isLeft (validateAudioPlan duplicate))
  assert "257 overlapping voices rejected before replacement" (isLeft (validateAudioPlan oversized))
  assert "NaN rejected" (isLeft (validateAudioPlan (fixturePlan {planMasterGain=0/0})))
  deterministicPartitionCheck
  checkpointPlacementChecks
  streamChecks
  scheduleChecks
  tempoChecks
  wobbleChecks
  synthChecks
  waveChecks
  pure "live_move/shorten/delete/pitch/keyup/panic/seek/loop/capacity/partition/stream/tempo/meters=pass"
  where isLeft (Left _) = True
        isLeft _ = False

waveChecks :: IO ()
waveChecks = do
  let cases =
        [(1,8,Builder.word8 0 <> Builder.word8 255,[-1,127/128]),
         (1,16,Builder.int16LE (-32768) <> Builder.int16LE 16384,[-1,0.5]),
         (1,24,Builder.byteString (ByteString.pack [0,0,128,0,0,64]),[-1,0.5]),
         (1,32,Builder.int32LE minBound <> Builder.int32LE 1073741824,[-1,0.5]),
         (3,32,Builder.floatLE (-0.25) <> Builder.floatLE 0.375,[-0.25,0.375]),
         (3,64,Builder.doubleLE (-0.25) <> Builder.doubleLE 0.375,[-0.25,0.375])]
      wave format bits payload =
        let samples = Builder.toLazyByteString payload
        in Lazy.toStrict $ Builder.toLazyByteString $
          Builder.byteString "RIFF" <> Builder.word32LE (36+fromIntegral (Lazy.length samples)) <>
          Builder.byteString "WAVEfmt " <> Builder.word32LE 16 <> Builder.word16LE format <>
          Builder.word16LE 1 <> Builder.word32LE 48000 <>
          Builder.word32LE (48000*fromIntegral bits `quot` 8) <> Builder.word16LE (bits `quot` 8) <>
          Builder.word16LE bits <> Builder.byteString "data" <> Builder.word32LE (fromIntegral (Lazy.length samples)) <>
          Builder.lazyByteString samples
  forM_ cases $ \(format,bits,payload,expected) -> case decodeWave (wave format bits payload) of
    Left failure -> fail ("Expected supported WAV " ++ show (format,bits,failure))
    Right pcm -> assert ("WAV normalized decoding " ++ show (format,bits)) (pcmFrames pcm == 2 && pcmSampleRate pcm == sampleRate && Vector.toList (pcmSamples pcm) == expected)
  let nanWave = wave 3 32 (Builder.floatLE (0/0) <> Builder.floatLE 0)
      compressed = wave 6 16 (Builder.int16LE 0 <> Builder.int16LE 0)
      truncated = ByteString.take 42 (wave 1 16 (Builder.int16LE 0 <> Builder.int16LE 0))
  forM_ [nanWave,compressed,truncated,ByteString.pack [82,73,70,70,0,0,0,0,87,65,86,69]] $ \invalid ->
    assert "invalid/NaN/compressed WAV rejected" (case decodeWave invalid of Left _ -> True; Right _ -> False)

deterministicPartitionCheck :: IO ()
deterministicPartitionCheck = do
  let instruments = [minBound .. maxBound]
      straight = AudioPlan 120 8000 0.1 Nothing
        [AudioTrack (Text.pack (show instrument)) instrument 0.2 (2*fromIntegral index/fromIntegral (length instruments-1)-1) False
          (defaultPatch {patchAttack=0.001,patchRelease=0.08,patchDelayBeats=0.03125,patchDelaySend=0.3})
          (if instrument == Sample then Just "pcm" else Nothing)
          ([Automation Gain [(0,0.2),(4000,0.4),(8000,0.1)],Automation Cutoff [(0,12000),(8000,500)]] ++
           if instrument == Synth then
             [Automation PmIndex [(0,0.5),(3999,4),(8000,1)], Automation WobbleRate [(0,1),(4100,4)]]
           else [])
          | (index,instrument) <- zip [0::Int ..] instruments]
        [AudioNote (Text.pack (show instrument)) (Text.pack (show instrument)) (fromIntegral index*67) 6000 (220.125+fromIntegral index*37.777) 0.7 | (index,instrument) <- zip [0::Int ..] instruments]
        [AudioSample "pcm" (PCM 44100 2 1000 (Vector.generate 2000 (\index -> realToFrac (sin (fromIntegral index*0.03)*0.1 :: Double))))]
      count = 16000
      legacy = straight
        {planTracks = filter ((/= Synth) . trackInstrument) (planTracks straight),
         planNotes = filter ((/= "Synth") . noteTrackId) (planNotes straight)}
      withBend track
        | supportsParameter (trackInstrument track) Bend = track {trackAutomation =
            Automation Bend [(1827,0),(3612,2.5),(3613,2.75),(3614,2.75),(7240,-2)] : trackAutomation track}
        | otherwise = track
      source = straight {planTracks = map withBend (planTracks straight)}
  withPlan legacy $ \plan -> withRuntime $ \runtime ->
    bracket (mallocArray (4096*2)) free $ \output -> do
      installPlan runtime plan; applyCommand runtime plan 1 0 0 0 0 0
      processBlock runtime plan output 1024
      before <- getAllocationCounter
      processBlock runtime plan output 4096
      after <- getAllocationCounter
      putStrLn ("legacy_instruments_automation_4096_frame_allocation_bytes=" ++ show (before-after))
      assert "legacy instruments with automation have bounded block entry allocation" (before-after <= 512)
  withPlan source $ \plan -> bracket (mallocArray (count*2)) free $ \whole -> bracket (mallocArray (count*2)) free $ \partitioned -> do
    withRuntime $ \runtime -> do
      installPlan runtime plan; applyCommand runtime plan 1 0 0 0 0 0
      processBlock runtime plan whole count
    withRuntime $ \runtime -> do
      installPlan runtime plan; applyCommand runtime plan 1 0 0 0 0 0
      processBlock runtime plan partitioned 1024
      before <- getAllocationCounter
      processBlock runtime plan partitioned 4096
      after <- getAllocationCounter
      putStrLn ("all_instruments_automation_4096_frame_allocation_bytes=" ++ show (before-after))
      assert "all instruments including tracks with bends have bounded block entry allocation" (before-after <= 512)
    withRuntime $ \runtime -> do
      installPlan runtime plan; applyCommand runtime plan 1 0 0 0 0 0
      let walk !offset sizes
            | offset >= count = pure ()
            | otherwise = case sizes of
                [] -> walk offset [1,31,33,64,511,97]
                size:rest -> do
                  let amount = min size (count-offset)
                  processBlock runtime plan (partitioned `plusPtr` (offset*8)) amount
                  walk (offset+amount) rest
      walk 0 []
    first <- peekArray (count*2) whole
    second <- peekArray (count*2) partitioned
    assert "all instruments, PCM pitch, automation and delay are block-partition deterministic" (first == second && any (/=0) first && all (\value -> not (isNaN value || isInfinite value)) first)

-- Retain the blocks deliberately. A stream backed by a single overwritten
-- buffer can appear correct to a sink that reads everything immediately.
collect :: AudioPlan -> Frame -> Frame -> [RenderTarget] -> IO [Vector.Vector Float]
collect source start end targets = do
  blocks <- newIORef (start,[])
  result <- streamAudio source start end targets $ \frame channels -> do
    (expected,_) <- readIORef blocks
    let count = case channels of
          (_,samples):_ -> Vector.length samples
          [] -> 0
    assert "stream order, absolute offsets and stereo lengths"
      (frame == expected && map fst channels == targets && even count && count > 0 && count <= 8192
        && all ((==count) . Vector.length . snd) channels)
    modifyIORef' blocks (\(_,acc) -> (frame + fromIntegral (count `quot` 2),channels:acc))
  either (fail . show) pure result
  (position,reverseBlocks) <- readIORef blocks
  assert "stream delivered exactly [start,end)" (position == end)
  pure [Vector.concat [v | block <- reverse reverseBlocks, (name,v) <- block, name == target] | target <- targets]

-- Exhaustively compare the planner with every placement, even placements
-- outside the hint set. The origin is available without using a slot.
checkpointPlacementChecks :: IO ()
checkpointPlacementChecks = do
  let universe = [1..8]
      gaps hints marks = foldl' max 0 [h - foldl' max 0 (filter (<= h) marks) | h <- hints]
  forM_ [0..3] $ \slots -> do
    let choices = filter ((<= slots) . length) (subsequences universe)
    forM_ (subsequences universe) $ \hints -> do
      let actual = chooseFrames slots hints
      assert "minimax prefix replay over 8-frame domain"
        (length actual <= slots && all ((>= gaps hints actual) . gaps hints) choices)

streamChecks :: IO ()
streamChecks = do
  let strip = (Mix.defaultStrip "voice") {Mix.stripOutput="music",Mix.stripInserts=[Mix.Insert Nothing False (Mix.Saturator 6 0.5)]}
      bus = (Mix.defaultStrip "music") {Mix.stripGain=0.5}
      voice = fixtureTrack {trackPatch=defaultPatch {patchAttack=0.001,patchRelease=0.01,patchDelaySend=0.8,
                patchDelayBeats=0.125,patchDelayFeedback=0.6}}
      source = fixturePlan
        { planLoop=Just (137,911), planLengthFrames=12000, planMasterGain=0.5
        , planTracks=[voice,fixtureTrack {trackId="unused"}]
        , planNotes=[fixtureNote {noteDurationFrames=600}]
        , planMixer=Mix.Mixer [strip] [bus] [] }
      targets = [BusStem "music",Master,TrackStem "unused",TrackStem "voice",RawMaster]
  full <- collect source 0 12000 targets
  [busOut,master,silent,trackOut,raw] <- pure full
  assert "one-pass post-insert stems feed the bus and master"
    (Vector.all (==0) silent && Vector.any (/=0) trackOut && busOut == Vector.map (*0.5) trackOut
      && Vector.drop 256 raw == Vector.drop 256 (Vector.map (*0.5) busOut) && master == raw)
  region <- collect source 2791 8999 targets
  assert "history, non-looping bounce and held blocks survive an irregular cut"
    (region == map (Vector.slice (2791*2) ((8999-2791)*2)) full
      && Vector.any (/=0) (Vector.slice (3000*2) 512 master))
  -- At the start of this range the instrument has ended. A fresh chase
  -- would see no voice, losing the ping-pong return asserted above.
  let stopped = source {planSilenceFrame=Just 3359}
  cut <- collect stopped 2800 9191 targets
  assert "explicit final cue silences every target exactly and excludes the tail"
    (renderLength stopped == 12000 && renderLength source > 12000 &&
     all (Vector.all (==0) . Vector.drop ((3359-2800)*2)) cut &&
     any (Vector.any (/=0) . Vector.take ((3359-2800)*2)) cut)
  let loud = fixturePlan
        { planTracks=[voice {trackGain=4}],planMasterGain=2
        , planNotes=[fixtureNote {noteId=Text.pack (show i)} | i <- [1::Int ..12]] }
  [unclipped,clipped] <- collect loud 0 921 [RawMaster,Master]
  assert "raw master preserves overload before the device safety clip"
    (Vector.any ((>1) . abs) unclipped && clipped == Vector.map (max (-1) . min 1) unclipped)
  forM_ [(-1,1,[Master]),(4,4,[Master]),(0,12001,[Master]),(0,1,[]),(0,1,[Master,Master]),
         (0,1,[TrackStem "missing"]),(0,1,[BusStem "missing"])] $ \(start,end,outputs) -> do
    result <- streamAudio stopped start end outputs (\_ _ -> fail "invalid stream reached sink")
    assert "invalid range or stem rejected before callback" (case result of Left _ -> True; _ -> False)
  invalid <- streamAudio (source {planLoop=Just (90,32)}) 0 100 [Master]
              (\_ _ -> fail "invalid plan reached sink")
  assert "offline admission checks loops before disabling them" (case invalid of Left _ -> True; _ -> False)
  withPlan (source {planLoop=Nothing}) $ \plan -> withRuntime $ \runtime ->
    bracket (mallocArray 24000) free $ \buffer -> bracket (mallocBytes Native.headerBytes) free $ \page -> do
      installPlan runtime plan
      applyCommand runtime plan 1 0 0 0 0 0
      processBlock runtime plan buffer 256
      before <- getAllocationCounter
      processBlock runtime plan (buffer `plusPtr` (256*8)) (12000-256)
      after <- getAllocationCounter
      assert "routed render stays within block allocation budget" (before-after <= 512)
      whole <- Vector.generateM 24000 (peekElemOff buffer)
      assert "stream master equals device kernel with an inserted bus" (master == whole)
      publishMeters runtime page
      n <- peekByteOff page sharedTrackCount :: IO Int32
      b <- peekByteOff page sharedBusCount :: IO Int32
      level <- peekByteOff page sharedTrackPeaks :: IO Float
      empty <- peekByteOff page (sharedTrackPeaks+8) :: IO Float
      returnLevel <- peekByteOff page sharedBusPeaks :: IO Float
      assert "shared meters preserve strip order and linear units" (n==2 && b==1 && level>0 && empty==0 && returnLevel==0.5*level)
      -- Command 4 chases the current notes. The only note has ended. Look
      -- past its 128-frame transition at the first scheduled echo.
      applyCommand runtime plan 4 0 2791 0 0 0
      processBlock runtime plan buffer 512
      chased <- Vector.generateM 512 (peekElemOff buffer . (+ (3000-2791)*2))
      let exact = Vector.slice (3000*2) 512 master
      assert "live seek intentionally drops the echo heard in a faithful cut"
        (Vector.all (==0) chased && Vector.any (/=0) exact)
      putStrLn ("live_seek_missing_echo_peak=" ++ show (Vector.foldl' max 0 (Vector.map abs exact)))

scheduleChecks :: IO ()
scheduleChecks = do
  let short = fixtureTrack {trackPatch=defaultPatch {patchAttack=0.001,patchRelease=0.005,patchDelaySend=0}}
      chord frame = [AudioNote (Text.pack (show (frame,index))) "voice" frame 240 440 0.1 | index <- [1..maxSongVoices]]
      pair = fixturePlan {planTracks=[short],planNotes=chord 0 ++ chord 480}
  withPlan pair $ \plan -> withRuntime $ \runtime -> bracket (mallocArray 2000) free $ \buffer -> do
    installPlan runtime plan
    applyCommand runtime plan 1 0 0 0 0 0
    processBlock runtime plan buffer 481
    lost <- runtimeOverflows runtime
    active <- mapM (voiceSnapshot runtime . stableId . noteId) (chord 480)
    assert "256 releases end on the exact frame that 256 new notes begin"
      (lost == 0 && all (maybe False ((==1) . snapshotAge)) active)
  let replacement = fixturePlan {planTracks=[short {trackId="new"}], planNotes=[]}
  withPlan fixturePlan $ \old -> withPlan replacement $ \new ->
    withRuntime $ \runtime -> bracket (mallocArray 1024) free $ \buffer -> do
      installPlan runtime old
      applyCommand runtime old 1 0 0 0 0 0
      applyCommand runtime old 8 (stableId "voice") 220 0.7 0 (stableId "key")
      processBlock runtime old buffer 351
      installPlan runtime new
      gone <- mapM (voiceSnapshot runtime . stableId) ["held","key"]
      assert "reusing a retired track slot cannot inherit a held key or note" (gone == [Nothing,Nothing])
  let destination instrument = fixturePlan {planTracks=[short {trackId="new",trackInstrument=instrument}],
                                           planNotes=[fixtureNote {noteTrackId="new"}]}
  withPlan (fixturePlan {planTracks=[short {trackInstrument=Choir}]}) $ \old ->
    withPlan (destination Synth) $ \new ->
      withRuntime $ \runtime -> bracket (mallocArray 1024) free $ \buffer -> do
        installPlan runtime old
        applyCommand runtime old 1 0 0 0 0 0
        processBlock runtime old buffer 317
        installPlan runtime new
        processBlock runtime new buffer 512
        held <- voiceSnapshot runtime (stableId "held")
        sound <- peekArray 1024 buffer
        assert "a moved note keeps its age and safely switches oscillator storage"
          (maybe False ((==829) . snapshotAge) held && any (/=0) sound && all (\x -> abs x <= 1) sound)

tempoChecks :: IO ()
tempoChecks = do
  let timed = fixturePlan
        { planTempoEvents=[(0,60),(1003,180),(1507,90)]
        , planTracks=[fixtureTrack {trackInstrument=Wobble,
                       trackAutomation=[Automation WobbleRate [(0,1),(2000,3)]]}] }
      cycles a b bpm = fromIntegral (b-a) * bpm * (1 + fromIntegral (a+b)/2000) / (60*48000)
      expected = cycles (320::Frame) 1003 60 + cycles (1003::Frame) 1507 180 + cycles (1507::Frame) 1738 90
  withPlan timed $ \plan -> do
    let track = trackAt plan 0
    area <- automationIntegral plan track 320 1738 0
    atEdge <- automationValue plan track WobbleRate 1003 0
    beforeEdge <- automationValue plan track WobbleRate 1002 0
    assert "beat-rate integral crosses off-grid tempo steps without ramping BPM"
      (abs (expected-area) < 1e-13 && abs (atEdge-2.003*180/(60*48000)) < 1e-15 &&
       abs (beforeEdge-2.002*60/(60*48000)) < 1e-15)
  let bad events = case validateAudioPlan (timed {planTempoEvents=events}) of Left _ -> True; _ -> False
  assert "tempo edge ordering and bounds are checked"
    (all bad [[(7,90),(7,100)],[(20,120),(8,90)],[(10,0)],[(8,0/0)],[(48001,150)]])
  let slow = timed {planTracks=[fixtureTrack {trackPatch=defaultPatch {patchDelayBeats=5}}]}
  assert "a slow tempo cannot overrun the delay ring" (case validateAudioPlan slow of Left _ -> True; _ -> False)
  let carrier rate = fixtureTrack {trackInstrument=Wobble,
        trackPatch=defaultPatch {patchWobbleRate=rate,patchDelaySend=0}}
      onEdge = fixturePlan {planTracks=[carrier 1],planNotes=[fixtureNote {noteStartFrame=1003}],
                            planTempoEvents=[(1003,240)]}
      fixed = onEdge {planTracks=[carrier 2],planTempoEvents=[]}
  [changed] <- collect onEdge 997 12000 [Master]
  [constant] <- collect fixed 997 12000 [Master]
  assert "a note starting on an off-grid BPM edge immediately uses the outgoing tempo"
    (changed == constant && Vector.any (/=0) changed)

wobbleChecks :: IO ()
wobbleChecks = do
  assert "legacy audio instrument ordinals stay stable" (map fromEnum [Bass,Pad,Bell,Lead,Pluck,Kick,Snare,Hat,Sample] == [0..8])
  forM_ [(120,0.5,48000),(120,1,24000),(120,2,12000),(120,3,8000),(120,4,6000),(90,2,16000)] $ \(tempo,rate,period) -> do
    signal <- capture (source Wobble tempo rate 96 0 4400) (2*period+1000)
    let closed = period-1000
        first = Vector.slice closed 1000 signal
        repeated = Vector.slice (closed+period) 1000 signal
        open = closed+period `quot` 2
    assert "wobble articulates across each tested rate/tempo period"
      (midStrength signal open > 2*midStrength signal closed && maxError first repeated < 3e-6)
  growl <- capture (source Wobble 120 1 96 0 4400) 40000
  bass <- capture (source Bass 120 1 96 0 4400) 40000
  mutedMids <- capture (source Wobble 120 1 96 0 20) 40000
  delayed <- capture (source Wobble 120 1 96 1739 4400) 40000
  let middle = 35000
      root = harmonicAt growl middle 1
      ratio signal = midStrength signal middle / harmonicAt signal middle 1
  assert "wobble mid-to-root ratio differs from level-matched bass" (ratio growl > 2*ratio bass)
  assert "cutoff removes the moving mids and retains the root"
    (ratio mutedMids < 0.01 && abs (harmonicAt mutedMids middle 1-root) < 1e-5)
  assert "wobble motion starts at the note onset independently of the song cursor"
    (maxError (Vector.slice 22000 13000 growl) (Vector.slice (22000+1739) 13000 delayed) < 3e-6)
  let swapAt = 11375
      afterSwap = 6000
  withPlan (source Wobble 120 1 96 0 4400) $ \original ->
    withPlan (source Wobble 120 4 96 0 4400) $ \faster -> withRuntime $ \runtime ->
      bracket (mallocArray (swapAt*2)) free $ \output -> do
        installPlan runtime original
        applyCommand runtime original 1 0 0 0 0 0
        processBlock runtime original output swapAt
        installPlan runtime faster
        processBlock runtime faster output afterSwap
        continued <- readLeft output afterSwap
        let steady = Vector.slice swapAt afterSwap growl
        assert "live rate change preserves the current motion phase and then changes its speed"
          (maxError (Vector.take 1 continued) (Vector.take 1 steady) < 3e-7 && maxError continued steady > 0.02)
  forM_ [3100,18000] $ \pitch -> do
    high <- capture (source Wobble 400 4 pitch 0 20000) 11000
    let level = (0.25-0.10*0.69)*0.7*0.2*sqrt 0.5
        rootOnly = Vector.generate 1000 (\index -> level*sin (2*pi*fromIntegral (index+10000)*pitch/fromIntegral sampleRate))
    assert "formants fade toward Nyquist without folded partials"
      (maxError (Vector.slice 10000 1000 high) rootOnly < 2e-7)
  putStrLn ("wobble_open_mid_to_root=" ++ show (ratio growl) ++ " bass_mid_to_root=" ++ show (ratio bass))
  where
    source instrument tempo rate pitch start cutoff = AudioPlan tempo 108000 0.2 Nothing
      [AudioTrack "growl" instrument 1 0 False
        (defaultPatch {patchAttack=0.005,patchRelease=0.06,patchDelaySend=0,patchTone=0.69,
          patchResonance=0.76,patchCutoff=cutoff,patchWobbleRate=rate}) Nothing []]
      [AudioNote "sustain" "growl" start (106000-start) pitch 0.7] []
    capture sourcePlan count = withPlan sourcePlan $ \plan -> withRuntime $ \runtime ->
      bracket (mallocArray (count*2)) free $ \output -> do
        installPlan runtime plan
        applyCommand runtime plan 1 0 0 0 0 0
        processBlock runtime plan output count
        readLeft output count
    readLeft :: Ptr Float -> Int -> IO (Vector.Vector Double)
    readLeft output count = Vector.generateM count (\index -> realToFrac <$> peekElemOff output (2*index))
    maxError left right = Vector.maximum (Vector.zipWith (\a b -> abs (a-b)) left right)
    midStrength signal start = sqrt (sum [harmonicAt signal start n ** 2 | n <- [4..47]])
    harmonicAt :: Vector.Vector Double -> Int -> Int -> Double
    harmonicAt signal start harmonic = sqrt (inPhase*inPhase+quadrature*quadrature) / 1000
      where
        window = Vector.slice start 2000 signal
        (inPhase,quadrature) = Vector.ifoldl' project (0,0) window
        project (!i,!q) index value =
          let t = 2*pi*fromIntegral index/2000
              weighted = value*(1-cos t)
              angle = 4*fromIntegral harmonic*t -- The window contains four root cycles and two bass-sub cycles.
          in (i+weighted*cos angle,q+weighted*sin angle)

synthChecks :: IO ()
synthChecks = do
  sineBank <- capture (clean {synthOscA = Oscillator Sine 2 0.8, synthOscB = Oscillator Sine 3.5 0.8})
  ring <- capture (clean {synthOscA = Oscillator Sine 2 0.8, synthOscB = Oscillator Sine 3.5 0.8, synthRingMix = 1})
  assert "oscillator sum contains both carriers"
    (at sineBank 400 > 0.005 && at sineBank 700 > 0.005 && at sineBank 1100 < 1e-6)
  assert "ring multiplication creates sum and difference frequencies"
    (at ring 300 > 0.004 && at ring 1100 > 0.004 && at ring 400 < 1e-6 && at ring 700 < 1e-6)
  let secondOnly = clean {synthOscA = Oscillator Sine 1 0, synthOscB = Oscillator Sine 5 1,
                          synthModRatio = 1.5, synthPmIndex = 1.5}
  withoutPm <- capture (secondOnly {synthOscBPm = 0})
  withPm <- capture (secondOnly {synthOscBPm = 1})
  assert "Depth on oscillator B generates independently expected PM sidebands"
    (at withoutPm 700 < 1e-6 && at withPm 700 > 0.002 && at withPm 1300 > 0.002)
  let subPatch = clean {synthSubLevel = 0.75, synthSubRatio = 0.5,
                        synthOscA = Oscillator Saw 1 0, synthOscB = Oscillator Pulse 2 0}
  sub <- capture subPatch
  distorted <- capture (subPatch {synthFold = 8, synthDrive = 12, synthBias = 0.8,
                                   synthFormant = 1, synthVowelDepth = 1})
  assert "the sub is outside the oscillator shaper and formant path"
    (sub == distorted && at sub 100 > 0.01 && at sub 200 < 1e-6)
  where
    clean = defaultSynthPatch {synthPmDepth = 0, synthPmIndex = 0, synthFold = 0,
                              synthDrive = 0, synthBias = 0, synthSubLevel = 0,
                              synthFormant = 0, synthVowelDepth = 0}
    capture synth = withPlan (source synth) $ \plan -> withRuntime $ \runtime ->
      bracket (mallocArray (28800*2)) free $ \output -> do
        installPlan runtime plan
        applyCommand runtime plan 1 0 0 0 0 0
        processBlock runtime plan output 28800
        Vector.generateM 4800 (\index -> realToFrac <$> peekElemOff output (2*(24000+index)))
    source synth = AudioPlan 168 28800 0.2 Nothing
      [AudioTrack "test" Synth 1 0 False (defaultPatch {patchCutoff=16000,patchDelaySend=0,patchSynth=synth}) Nothing []]
      [AudioNote "held" "test" 0 28800 200 0.9] []
    at :: Vector.Vector Double -> Double -> Double
    at signal frequency = 2*sqrt (inPhase*inPhase+quadrature*quadrature) / fromIntegral (Vector.length signal)
      where
        (inPhase,quadrature) = Vector.ifoldl' project (0,0) signal
        project (!i,!q) index value =
          let angle = 2*pi*fromIntegral index*frequency/fromIntegral sampleRate
          in (i+value*cos angle,q+value*sin angle)

deviceReferenceProbe :: FilePath -> IO Text
deviceReferenceProbe directory = runInBoundThread $ withPlan impulse $ \first -> withPlan reordered $ \second -> withRuntime $ \runtime ->
  bracket (mallocArray (count*2)) free $ \capture -> alloca $ \errorPointer -> do
    device <- Native.deviceOpen errorPointer
    when (device == nullPtr) (peek errorPointer >>= \code -> fail ("WASAPI probe open failed: " ++ show (code::Int32)))
    flip finally (Native.deviceClose device) $ do
      installPlan runtime first; applyCommand runtime first 1 0 0 0 0 0
      initial <- Native.deviceBegin device
      when (initial > 0) $ do
        buffer <- Native.deviceBuffer device
        fillBytes buffer 0 (fromIntegral initial*8)
        Native.deviceEnd device >>= \code -> assert "prime native device" (code >= 0)
      Native.deviceStart device >>= \code -> assert "start native device" (code >= 0)
      let supply !offset !swapped !maximumTime !late !packets
            | offset >= count = pure (maximumTime,late,packets)
            | otherwise = do
                signaled <- Native.deviceWait device 1000
                assert "native event arrived" (signaled == 1)
                start <- Native.clockSeconds
                available <- Native.deviceBegin device
                assert "native render buffer acquired" (available >= 0)
                if available == 0 then supply offset swapped maximumTime late packets else do
                  buffer <- Native.deviceBuffer device
                  let amount = min (fromIntegral available) (count-offset)
                      beforeSwap = max 0 (min amount (swapAt-offset))
                  if not swapped && offset+amount > swapAt then do
                    when (beforeSwap > 0) (processBlock runtime first buffer beforeSwap)
                    installPlan runtime second
                    processBlock runtime second (buffer `plusPtr` (beforeSwap*8)) (amount-beforeSwap)
                  else processBlock runtime (if swapped then second else first) buffer amount
                  copyBytes (capture `plusPtr` (offset*8)) buffer (amount*8)
                  when (amount < fromIntegral available) (fillBytes (buffer `plusPtr` (amount*8)) 0 ((fromIntegral available-amount)*8))
                  Native.deviceEnd device >>= \code -> assert "native samples supplied" (code >= 0)
                  finish <- Native.clockSeconds
                  let micros = (finish-start)*1e6
                      deadline = fromIntegral available/fromIntegral sampleRate*1e6
                  supply (offset+amount) (swapped || offset+amount > swapAt) (max maximumTime micros) (late+if micros > deadline then 1 else 0) (packets+1)
      (maximumTime,late,packets) <- supply 0 False 0 (0::Int) (0::Int)
      starvation <- Native.deviceStarvation device
      supplied <- peekArray (count*2) capture
      let expected = concatMap (\(left,right) -> [left,right]) (referenceImpulse specification count)
          maxError = foldl' max 0 (zipWith (\a b -> abs (realToFrac a-realToFrac b :: Double)) supplied expected)
          faulty = concatMap (\(left,right) -> [left,right]) (referenceWithDelayReset specification swapAt count)
          faultyError = foldl' max 0 (zipWith (\a b -> abs (realToFrac a-realToFrac b :: Double)) supplied faulty)
      assert "ACTUAL supplied WASAPI samples match independent reference" (maxError <= 2e-7 && faultyError > 1e-7)
      withBinaryFile (directory </> "wasapi-supplied-reference.wav") WriteMode $ \handle -> bracket (mallocBytes (count*6)) free $ \bytes -> do
        writeWaveHeader handle (fromIntegral count)
        writePCM24Block handle capture bytes count
      pure (Text.pack ("wasapi_supplied_frames=" ++ show count ++ " packets=" ++ show packets ++ " max_reference_error=" ++ show maxError ++ " rejected_reset_fault=" ++ show faultyError ++ " max_processing_us=" ++ show maximumTime ++ " late=" ++ show late ++ " observed_starvation=" ++ show starvation))
  where
    count = 18000
    swapAt = 3000
    specification = ImpulseReference sampleRate 17000 0.001 0.005 225 0.65 0.08
    patch = defaultPatch {patchAttack=0.001,patchRelease=0.005,patchCutoff=17000,
      patchResonance=0,patchDelaySend=1,patchDelayBeats=0.03125,patchDelayFeedback=0.65}
    silent = AudioTrack "silent" Bass 0 0 True patch Nothing []
    sounding = AudioTrack "impulse" Sample 1 0 False patch (Just "pcm") []
    impulse = AudioPlan 400 12000 0.08 Nothing [silent,sounding] [AudioNote "impulse" "impulse" 0 1 261.6255653005986 1] [AudioSample "pcm" (PCM sampleRate 1 1 (Vector.singleton 1))]
    reordered = impulse {planTracks=reverse (planTracks impulse)}
