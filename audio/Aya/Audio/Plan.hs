{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Audio.Plan
  ( PreparedPlan, preparePlan, prepareOfflinePlan, validateAudioPlan, writePlan, checkFlatPlan
  , stableId, maxTracks, maxNotes, maxVoices, maxSongVoices, delayCapacity
  , trackStride, noteStride, sampleStride, planHeaderBytes, noteAt, trackAt
  , planTailFrames, preparedSource, preparedBytes, lookupNote, automationValue, automationIntegral
  , hasBend, fillBendRatios
  , preparedMixer, mixPlanAt, tempoAt, nextTempoFrame, delayAt
  ) where

import Aya.Audio.Native (slotBytes)
import Aya.Audio.Layout
import qualified Aya.Audio.Mix as Mix
import qualified Aya.Audio.Mix.Runtime as Mix
import Aya.Audio.Types
import Control.Monad (forM_, unless, foldM)
import Data.Bits (xor, (.&.))
import qualified Data.ByteString as ByteString
import Data.Int
import Data.List (sortOn, mapAccumL)
import qualified Data.Map.Strict as Map
import qualified Data.IntMap.Strict as IntMap
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import Data.Word
import Foreign (Ptr, plusPtr, castPtr, fillBytes, copyBytes, peekElemOff, pokeElemOff, peekByteOff, pokeByteOff)
import qualified Data.Vector.Storable as Vector

maxTracks, maxNotes, maxVoices, maxSongVoices, delayCapacity :: Int
maxTracks = Mix.maxMixTracks
maxNotes = 131072
maxSongVoices = 256
maxVoices = maxSongVoices + 32
delayCapacity = 4 * sampleRate

trackStride, noteStride, sampleStride, planHeaderBytes, hashCapacity :: Int
trackStride = flatAutomationRanges + 8*(fromEnum (maxBound :: Parameter)+1)
noteStride = 48
sampleStride = 32
planHeaderBytes = flatMixBase + Mix.mixPlanBytes
hashCapacity = maxNotes*2

maxTempoEvents, maxAutomation, maxFlatPoints, tempoStride :: Int
maxTempoEvents = 8192
maxAutomation = 262144
maxFlatPoints = maxAutomation + maxTracks*(maxTempoEvents+1)
tempoStride = 16

mixPlanAt :: Ptr Word8 -> Ptr Word8
mixPlanAt plan = plan `plusPtr` flatMixBase
{-# INLINE mixPlanAt #-}

flatPlanVersion :: Int32
flatPlanVersion = 5

automationStride :: Int
automationStride = 24

data PreparedPlan = PreparedPlan
  { preparedSourceValue :: !AudioPlan
  , preparedMixerValue :: !Mix.MixPlan
  , sortedNotes :: ![AudioNote]
  , flattenedAutomation :: ![(Frame, Double, Double)]
  , automationRanges :: ![[(Int, Int)]]
  , sampleOffsets :: ![Int]
  , layoutNotes :: !Int
  , layoutAutomation :: !Int
  , layoutSamples :: !Int
  , layoutHashes :: !Int
  , layoutIntervals :: !Int
  , layoutTempos :: !Int
  , layoutPCM :: !Int
  , layoutBytes :: !Int
  }

preparedSource :: PreparedPlan -> AudioPlan
preparedSource = preparedSourceValue

preparedMixer :: PreparedPlan -> Mix.MixPlan
preparedMixer = preparedMixerValue

preparedBytes :: PreparedPlan -> Int
preparedBytes = layoutBytes

stableId :: Text -> Word64
stableId = nonzero . ByteString.foldl' (\h byte -> (h `xor` fromIntegral byte) * 1099511628211) 14695981039346656037 . Text.encodeUtf8
  where nonzero 0 = 1
        nonzero value = value

require :: Bool -> Text -> Either AudioError ()
require condition message = unless condition (Left (AudioError message))

finite :: Double -> Bool
finite value = not (isNaN value || isInfinite value)

within :: Text -> Double -> Double -> Double -> Either AudioError ()
within name lo hi value = require (finite value && value >= lo && value <= hi)
  (name <> " must be finite and between " <> Text.pack (show lo) <> " and " <> Text.pack (show hi))

uniqueIds :: Text -> [Text] -> Either AudioError ()
uniqueIds kind ids = do
  require (all (not . Text.null) ids) (kind <> " IDs must not be empty")
  require (length ids == Set.size (Set.fromList ids)) (kind <> " IDs must be unique")
  require (length ids == Set.size (Set.fromList (map stableId ids))) (kind <> " IDs have a 64-bit identity collision; rename one ID")

validateAudioPlan :: AudioPlan -> Either AudioError ()
validateAudioPlan = fmap (const ()) . preparePlan

-- Keep admission identical to playback. Only the accepted plan may have
-- transport looping disabled for a linear bounce.
prepareOfflinePlan :: AudioPlan -> Either AudioError PreparedPlan
prepareOfflinePlan source = do
  prepared <- preparePlan source
  pure prepared {preparedSourceValue=source {planLoop=Nothing}}

preparePlan :: AudioPlan -> Either AudioError PreparedPlan
preparePlan source = do
  let tracks = planTracks source
      notes = planNotes source
      samples = planSamples source
      trackIds = Set.fromList (map trackId tracks)
      sampleIds = Set.fromList (map sampleId samples)
      endLimit = fromIntegral sampleRate * 4 * 60 * 60
      tempos = planTempoEvents source
      slowest = minimum (activeTempos source)
  within "Tempo" 20 400 (planTempo source)
  within "Master gain" 0 2 (planMasterGain source)
  require (planLengthFrames source > 0 && planLengthFrames source <= endLimit) "Song length must be positive and at most four hours"
  require (length tracks <= maxTracks) "Audio capacity is 64 tracks; reduce the track count"
  require (length notes <= maxNotes) "Audio capacity is 131072 resolved notes; shorten or simplify the arrangement"
  require (length tempos <= maxTempoEvents) "Audio capacity is 8192 tempo changes"
  require (strictlyIncreasing (map fst tempos)) "Tempo frames must be strictly increasing"
  forM_ tempos $ \(frame,bpm) -> do
    require (frame >= 0 && frame <= planLengthFrames source) "Tempo event lies outside the song"
    within "Tempo event BPM" 20 400 bpm
  forM_ (planSilenceFrame source) $ \frame ->
    require (frame >= 0 && frame <= planLengthFrames source) "Silence cue lies outside the song"
  require (length samples <= 32) "Audio capacity is 32 sample assets"
  uniqueIds "Track" (map trackId tracks)
  uniqueIds "Note" (map noteId notes)
  uniqueIds "Sample" (map sampleId samples)
  mixer <- either (Left . AudioError) Right $
    Mix.compileMixer [(trackId t, trackMuted t) | t <- tracks] (planMixer source)
  forM_ (planLoop source) $ \(start,end) ->
    require (start >= 0 && end > start && end <= planLengthFrames source) "Loop must be a nonempty interval inside the song"
  forM_ tracks $ \track -> do
    let patch = trackPatch track
    within "Track gain" 0 4 (trackGain track)
    within "Track pan" (-1) 1 (trackPan track)
    within "Attack seconds" 0.001 10 (patchAttack patch)
    within "Release seconds" 0.005 20 (patchRelease patch)
    within "Cutoff Hz" 20 20000 (patchCutoff patch)
    within "Resonance" 0 (if trackInstrument track `elem` [Wobble,Synth,Fracture] then 1 else 0.95) (patchResonance patch)
    within "Tone" 0 1 (patchTone patch)
    within "Delay send" 0 1 (patchDelaySend patch)
    within "Delay beats" 0.03125 16 (patchDelayBeats patch)
    within "Delay feedback" 0 0.92 (patchDelayFeedback patch)
    within "Wobble cycles per quarter note" wobbleRateMin wobbleRateMax (patchWobbleRate patch)
    forM_ (synthPatchRanges (patchSynth patch)) $ \(name,(lo,hi),value) ->
      within ("Synth " <> name) lo hi value
    require (patchDelayBeats patch * 60 / slowest <= 4) "Tempo-synced delay exceeds four seconds at the slowest tempo; reduce delay beats"
    forM_ (trackSampleId track) $ \identity -> require (Set.member identity sampleIds) "Track refers to a missing sample asset"
    require (trackInstrument track /= Sample || maybe False (`Set.member` sampleIds) (trackSampleId track)) "A sample instrument needs a decoded WAV asset"
    let parameters = map automationParameter (trackAutomation track)
    require (length parameters == Set.size (Set.fromList parameters)) "Each automation parameter may appear once per track"
    forM_ (trackAutomation track) $ \lane -> do
      let points = automationPoints lane
          parameter = automationParameter lane
          (lo,hi) = parameterRange parameter
      require (supportsParameter (trackInstrument track) parameter) "Automation parameter does not belong to this instrument"
      require (strictlyIncreasing (map fst points)) "Automation frames must be strictly increasing"
      forM_ points $ \(frame,value) -> do
        require (frame >= 0 && frame <= planLengthFrames source) "Automation point lies outside the song"
        within ("Automated " <> Text.pack (show parameter)) lo hi value
  forM_ notes $ \note -> do
    require (Set.member (noteTrackId note) trackIds) "Note refers to a missing track"
    require (noteStartFrame note >= 0 && noteDurationFrames note > 0 && noteStartFrame note < planLengthFrames source && noteDurationFrames note <= endLimit && noteStartFrame note + noteDurationFrames note <= planLengthFrames source) "A note interval lies outside the song"
    within "Note frequency Hz" 8 20000 (noteFrequency note)
    within "Note velocity" 0 1 (noteVelocity note)
  forM_ samples $ \sample -> do
    let pcm = samplePCM sample
    require (pcmSampleRate pcm >= 8000 && pcmSampleRate pcm <= 384000) "WAV sample rate must be 8000..384000 Hz"
    require (pcmChannels pcm `elem` [1,2]) "Only mono/stereo WAV samples are supported"
    require (pcmFrames pcm > 0 && pcmFrames pcm <= (24*1024*1024) `quot` pcmChannels pcm && Vector.length (pcmSamples pcm) == pcmFrames pcm * pcmChannels pcm) "Decoded sample length does not match its metadata or exceeds capacity"
    require (Vector.all (\x -> not (isNaN x || isInfinite x) && abs x <= 8) (pcmSamples pcm)) "Sample has nonfinite or excessively loud values"
  let sampleValues = sum (map (Vector.length . pcmSamples . samplePCM) samples)
      releases = Map.fromList [(trackId track, ceiling (patchRelease (trackPatch track) * fromIntegral sampleRate) :: Frame) | track <- tracks]
      occupancy = sortOn fst $ concat [[(noteStartFrame n,1 :: Int),(noteStartFrame n + noteDurationFrames n + Map.findWithDefault 0 (noteTrackId n) releases,-1)] | n <- notes, noteVelocity n > 0]
      groupedOccupancy = [(time,sum (map snd rest)+delta) | ((time,delta):rest) <- groupOnFirst occupancy]
      peak = maximum (0 : scanl (\count (_,delta) -> count + delta) 0 groupedOccupancy)
  require (peak <= maxSongVoices) ("Arrangement needs " <> Text.pack (show peak) <> " simultaneous voices including release tails; capacity is 256")
  require (sampleValues <= 24 * 1024 * 1024) "Decoded samples exceed 96 MiB; trim the WAV assets or use shorter material"
  require (sum [length (automationPoints lane) | track <- tracks, lane <- trackAutomation track] <= maxAutomation)
    "Audio capacity is 262144 automation points"
  let lanes track = [laneSamples track parameter (findLane parameter (trackAutomation track)) | parameter <- [minBound .. maxBound]]
      allLanes = map lanes tracks
      (pointCount,ranges) = mapAccumL rangesForTrack 0 allLanes
      points = concat (concat allLanes)
      notesOffset = planHeaderBytes + length tracks * trackStride
      automationOffset = notesOffset + length notes * noteStride
      samplesOffset = automationOffset + pointCount * automationStride
      hashesOffset = samplesOffset + length samples * sampleStride
      intervalsOffset = hashesOffset + hashCapacity * 4
      temposOffset = intervalsOffset + hashCapacity * 8
      pcmOffset = temposOffset + length tempos * tempoStride
      (_,pcmOffsets) = mapAccumL (\offset sample -> (offset + Vector.length (pcmSamples (samplePCM sample)) * 4, offset)) pcmOffset samples
      bytes = pcmOffset + sampleValues * 4
  require (pointCount <= maxFlatPoints) "Expanded tempo and automation data exceed the flat plan capacity"
  require (bytes <= slotBytes) "Flat execution plan exceeds 128 MiB; reduce assets or events"
  let orderedNotes = sortOn (\n -> (noteStartFrame n, stableId (noteId n))) notes
  validateHashProbes (map (stableId . noteId) orderedNotes)
  pure PreparedPlan
    { preparedSourceValue = source, preparedMixerValue = mixer, sortedNotes = orderedNotes
    , flattenedAutomation = points, automationRanges = ranges, sampleOffsets = pcmOffsets
    , layoutNotes = notesOffset, layoutAutomation = automationOffset, layoutSamples = samplesOffset
    , layoutHashes = hashesOffset, layoutIntervals = intervalsOffset, layoutTempos = temposOffset
    , layoutPCM = pcmOffset, layoutBytes = bytes }
  where
    strictlyIncreasing times = and (zipWith (<) times (drop 1 times))
    laneSamples track parameter lane
      | parameter == WobbleRate && not (null (planTempoEvents source))
        && supportsParameter (trackInstrument track) WobbleRate =
          timedRates source (patchWobbleRate (trackPatch track)) points
      | parameter == WobbleRate = integralSamples [(frame, cyclesPerFrame (planTempo source) rate) | (frame,rate) <- points]
      | parameter == Bend && all ((== 0) . snd) points = []
      | otherwise = [(frame,value,0) | (frame,value) <- points]
      where points = maybe [] automationPoints lane
    findLane _ [] = Nothing
    findLane parameter (lane:rest) | automationParameter lane == parameter = Just lane
                                 | otherwise = findLane parameter rest
    rangesForTrack offset lanes = mapAccumL (\start points -> (start + length points,(start,length points))) offset lanes
    groupOnFirst [] = []
    groupOnFirst (first:rest) = let (same,remaining) = span ((== fst first) . fst) rest in (first:same) : groupOnFirst remaining

cyclesPerFrame :: Double -> Double -> Double
cyclesPerFrame tempo rate = rate * tempo / (60 * fromIntegral sampleRate)

activeTempos :: AudioPlan -> [Double]
activeTempos source = case planTempoEvents source of
  (0,first):rest -> first : map snd rest
  events -> planTempo source : map snd events

-- Split the rate curve at tempo edges. The value column retains cycles/beat
-- so a tempo step cannot turn into a linear glide. Each interval's integral
-- uses the tempo at its left edge, including at a note-on or a seek.
timedRates :: AudioPlan -> Double -> [(Frame,Double)] -> [(Frame,Double,Double)]
timedRates source fallback points = case Set.toAscList boundaries of
  [] -> []
  first:rest -> walk 0 first (valueAt first) rest
  where
    curve = Map.fromDistinctAscList points
    tempos = Map.fromDistinctAscList (planTempoEvents source)
    boundaries = Set.insert 0 (Map.keysSet curve <> Map.keysSet tempos)
    bpmAt frame = maybe (planTempo source) snd (Map.lookupLE frame tempos)
    valueAt frame = case (Map.lookupLE frame curve,Map.lookupGE frame curve) of
      (Just (a,x),Just (b,y)) | a < b -> x+(y-x)*fromIntegral (frame-a)/fromIntegral (b-a)
      (Just (_,x),_) -> x
      (_,Just (_,y)) -> y
      _ -> fallback
    walk !area !frame !rate rest = (frame,rate,area) : case rest of
      [] -> []
      next:more ->
        let nextRate = valueAt next
            cycles = fromIntegral (next-frame)*cyclesPerFrame (bpmAt frame) ((rate+nextRate)*0.5)
        in walk (area+cycles) next nextRate more

integralSamples :: [(Frame,Double)] -> [(Frame,Double,Double)]
integralSamples [] = []
integralSamples ((frame,value):points) = first : tailSamples first points
  where
    first = (frame,value,fromIntegral frame*value)
    tailSamples _ [] = []
    tailSamples (previousFrame,previousValue,previousArea) ((time,rate):rest) =
      let area = previousArea + fromIntegral (time-previousFrame) * (rate+previousValue) * 0.5
          point = (time,rate,area)
      in point : tailSamples point rest

validateHashProbes :: [Word64] -> Either AudioError ()
validateHashProbes identities = () <$ foldM insert IntMap.empty identities
  where
    insert table identity = probe 0 (fromIntegral identity .&. (hashCapacity-1))
      where
        probe !steps !position
          | steps >= (64 :: Int) = Left (AudioError "Note identities form an excessive lookup cluster; rename note IDs or split the project")
          | IntMap.member position table = probe (steps+1) ((position+1) .&. (hashCapacity-1))
          | otherwise = Right (IntMap.insert position identity table)

writePlan :: Ptr Word8 -> PreparedPlan -> IO ()
writePlan target prepared = do
  let source = preparedSource prepared
      tracks = planTracks source
      samples = planSamples source
      trackIndexes = Map.fromList (zip (map trackId tracks) [0 :: Int ..])
      sampleIndexes = Map.fromList (zip (map sampleId samples) [0 :: Int ..])
      notes = sortedNotes prepared
      writeI :: Int -> Int -> IO ()
      writeI offset value = pokeByteOff target offset (fromIntegral value :: Int64)
      writeN :: Int -> Int -> IO ()
      writeN offset value = pokeByteOff target offset (fromIntegral value :: Int32)
  fillBytes target 0 (layoutPCM prepared)
  pokeByteOff target 0 (0x41594131 :: Word32)
  pokeByteOff target 4 flatPlanVersion
  writeN 8 (length tracks); writeN 12 (length notes)
  writeN 16 (length (flattenedAutomation prepared)); writeN 20 (length samples)
  writeI 24 (layoutBytes prepared); pokeByteOff target 32 (planLengthFrames source)
  pokeByteOff target 40 (planTempo source); pokeByteOff target 48 (planMasterGain source)
  pokeByteOff target 56 (maybe (-1) fst (planLoop source)); pokeByteOff target 64 (maybe (-1) snd (planLoop source))
  writeI 72 (layoutNotes prepared); writeI 80 (layoutAutomation prepared)
  writeI 88 (layoutSamples prepared); writeI 96 (layoutPCM prepared)
  writeI 104 (layoutIntervals prepared); writeI 112 (layoutHashes prepared)
  writeN flatTempoCount (length (planTempoEvents source))
  writeI flatTempoOffset (layoutTempos prepared)
  pokeByteOff target flatSilenceFrame (maybe (-1) id (planSilenceFrame source))
  Mix.writeMixPlan (mixPlanAt target) (preparedMixer prepared)
  forM_ (zip [0..] (planTempoEvents source)) $ \(index,(frame,bpm)) -> do
    let offset = layoutTempos prepared + index*tempoStride
    pokeByteOff target offset frame
    pokeByteOff target (offset+8) bpm
  forM_ (zip3 [0..] tracks (automationRanges prepared)) $ \(index,track,ranges) -> do
    let pointer = trackAt target index
        patch = trackPatch track
    pokeByteOff pointer flatTrackId (stableId (trackId track))
    pokeByteOff pointer flatInstrument (fromIntegral (fromEnum (trackInstrument track)) :: Int32)
    pokeByteOff pointer flatMuted (if trackMuted track then 1 else 0 :: Int32)
    forM_ [(flatGain, trackGain track), (flatPan, trackPan track), (flatCutoff, patchCutoff patch),
           (flatResonance, patchResonance patch), (flatTone, patchTone patch),
           (flatDelaySend, patchDelaySend patch), (flatDelayFeedback, patchDelayFeedback patch)] $
      \(offset,value) -> pokeByteOff pointer offset value
    pokeByteOff pointer flatDelayBeats (patchDelayBeats patch)
    pokeByteOff pointer flatAttackFrames (patchAttack patch * fromIntegral sampleRate)
    pokeByteOff pointer flatReleaseFrames (patchRelease patch * fromIntegral sampleRate)
    pokeByteOff pointer flatSampleIndex (fromIntegral (maybe (-1) (\identity -> Map.findWithDefault (-1) identity sampleIndexes) (trackSampleId track)) :: Int32)
    pokeByteOff pointer flatWobbleStep (cyclesPerFrame (planTempo source) (patchWobbleRate patch))
    writeSynthPatch pointer (patchSynth patch)
    forM_ (zip [flatAutomationRanges,flatAutomationRanges+8 ..] ranges) $ \(offset,(start,count)) -> do
      pokeByteOff pointer offset (fromIntegral start :: Int32)
      pokeByteOff pointer (offset+4) (fromIntegral count :: Int32)
  forM_ (zip [0..] notes) $ \(index,note) -> do
    let pointer = target `plusPtr` (layoutNotes prepared + index * noteStride)
    pokeByteOff pointer flatNoteId (stableId (noteId note))
    pokeByteOff pointer flatNoteTrack (fromIntegral (Map.findWithDefault (-1) (noteTrackId note) trackIndexes) :: Int32)
    pokeByteOff pointer flatNoteStart (noteStartFrame note)
    pokeByteOff pointer flatNoteEnd (noteStartFrame note + noteDurationFrames note)
    pokeByteOff pointer flatNoteFrequency (noteFrequency note); pokeByteOff pointer flatNoteVelocity (noteVelocity note)
  forM_ (zip [0..] (flattenedAutomation prepared)) $ \(index,(frame,value,area)) -> do
    let offset = layoutAutomation prepared + index*automationStride
    pokeByteOff target offset frame
    pokeByteOff target (offset+8) value
    pokeByteOff target (offset+16) area
  forM_ (zip3 [0..] samples (sampleOffsets prepared)) $ \(index,sample,offset) -> do
    let pointer = target `plusPtr` (layoutSamples prepared + index * sampleStride)
        pcm = samplePCM sample
    pokeByteOff pointer flatSampleId (stableId (sampleId sample))
    pokeByteOff pointer flatSampleRate (fromIntegral (pcmSampleRate pcm) :: Int32)
    pokeByteOff pointer flatSampleChannels (fromIntegral (pcmChannels pcm) :: Int32)
    pokeByteOff pointer flatSampleFrames (fromIntegral (pcmFrames pcm) :: Int64)
    pokeByteOff pointer flatSampleData (fromIntegral offset :: Int64)
    Vector.unsafeWith (pcmSamples pcm) $ \samplesPointer -> copyBytes (target `plusPtr` offset) samplesPointer (Vector.length (pcmSamples pcm)*4)
  let hashes = castPtr (target `plusPtr` layoutHashes prepared) :: Ptr Int32
      intervals = castPtr (target `plusPtr` layoutIntervals prepared) :: Ptr Int64
  fillBytes hashes 255 (hashCapacity*4)
  forM_ (zip [0..] notes) $ \(index,note) -> insertHash hashes (stableId (noteId note)) index
  forM_ (zip [0..] notes) $ \(index,note) -> pokeElemOff intervals (maxNotes+index) (noteStartFrame note + noteDurationFrames note)
  let buildTree !index | index <= 0 = pure ()
                       | otherwise = do
                           left <- peekElemOff intervals (index*2)
                           right <- peekElemOff intervals (index*2+1)
                           pokeElemOff intervals index (max left right)
                           buildTree (index-1)
  buildTree (maxNotes-1)
  where
    insertHash :: Ptr Int32 -> Word64 -> Int -> IO ()
    insertHash hashes key index = probe (fromIntegral key .&. (hashCapacity-1))
      where probe !position = do
              entry <- peekElemOff hashes position
              if entry < 0 then pokeElemOff hashes position (fromIntegral index)
                else probe ((position+1) .&. (hashCapacity-1))

checkFlatPlan :: Ptr Word8 -> IO Bool
checkFlatPlan plan = do
  magic <- peekByteOff plan 0 :: IO Word32
  version <- peekByteOff plan 4 :: IO Int32
  tracks <- peekByteOff plan 8 :: IO Int32
  notes <- peekByteOff plan 12 :: IO Int32
  automation <- peekByteOff plan 16 :: IO Int32
  samples <- peekByteOff plan 20 :: IO Int32
  bytes <- peekByteOff plan 24 :: IO Int64
  notesOffset <- peekByteOff plan flatNotesOffset :: IO Int64
  automationOffset <- peekByteOff plan flatAutomationOffset :: IO Int64
  samplesOffset <- peekByteOff plan flatSamplesOffset :: IO Int64
  hashesOffset <- peekByteOff plan flatHashesOffset :: IO Int64
  intervalsOffset <- peekByteOff plan flatIntervalsOffset :: IO Int64
  temposOffset <- peekByteOff plan flatTempoOffset :: IO Int64
  tempos <- peekByteOff plan flatTempoCount :: IO Int32
  pcmOffset <- peekByteOff plan flatPCMOffset :: IO Int64
  if (magic == 0x41594131 && version == flatPlanVersion &&
    tracks >= 0 && tracks <= fromIntegral maxTracks && notes >= 0 && notes <= fromIntegral maxNotes &&
    automation >= 0 && automation <= fromIntegral maxFlatPoints && samples >= 0 && samples <= 32 &&
    tempos >= 0 && tempos <= fromIntegral maxTempoEvents &&
    notesOffset == fromIntegral planHeaderBytes+fromIntegral tracks*fromIntegral trackStride &&
    automationOffset == notesOffset+fromIntegral notes*fromIntegral noteStride &&
    samplesOffset == automationOffset+fromIntegral automation*fromIntegral automationStride &&
    hashesOffset == samplesOffset+fromIntegral samples*fromIntegral sampleStride &&
    intervalsOffset == hashesOffset+fromIntegral hashCapacity*4 &&
    temposOffset == intervalsOffset+fromIntegral hashCapacity*8 &&
    pcmOffset == temposOffset+fromIntegral tempos*fromIntegral tempoStride &&
    bytes >= pcmOffset && bytes <= fromIntegral slotBytes)
    then Mix.checkMixPlan (mixPlanAt plan) (fromIntegral tracks)
    else pure False

trackAt :: Ptr Word8 -> Int -> Ptr Word8
trackAt plan index = plan `plusPtr` (planHeaderBytes + index*trackStride)
{-# INLINE trackAt #-}

noteAt :: Ptr Word8 -> Int -> IO (Ptr Word8)
noteAt plan index = do
  offset <- peekByteOff plan flatNotesOffset :: IO Int64
  pure (plan `plusPtr` (fromIntegral offset + index*noteStride))
{-# INLINE noteAt #-}

lookupNote :: Ptr Word8 -> Word64 -> IO Int
lookupNote plan identity = do
  offset <- peekByteOff plan flatHashesOffset :: IO Int64
  let hashes = castPtr (plan `plusPtr` fromIntegral offset) :: Ptr Int32
      probe :: Int -> Int -> IO Int
      probe !position !remaining
        | remaining == 0 = pure (-1)
        | otherwise = do
            index <- peekElemOff hashes position
            if index < 0 then pure (-1) else do
              pointer <- noteAt plan (fromIntegral index)
              found <- peekByteOff pointer flatNoteId
              if found == identity then pure (fromIntegral index)
                else probe ((position+1) .&. (hashCapacity-1)) (remaining-1)
  probe (fromIntegral identity .&. (hashCapacity-1)) 64

writeSynthPatch :: Ptr Word8 -> SynthPatch -> IO ()
writeSynthPatch track patch = do
  let oscA = synthOscA patch
      oscB = synthOscB patch
  pokeByteOff track flatSynthShapeA (fromIntegral (fromEnum (oscShape oscA)) :: Int32)
  pokeByteOff track flatSynthShapeB (fromIntegral (fromEnum (oscShape oscB)) :: Int32)
  forM_
    [ (flatSynthRatioA,oscRatio oscA), (flatSynthRatioB,oscRatio oscB)
    , (flatSynthLevelA,oscLevel oscA), (flatSynthLevelB,oscLevel oscB)
    , (flatSynthModRatio,synthModRatio patch), (flatSynthPmIndex,synthPmIndex patch)
    , (flatSynthPmDepth,synthPmDepth patch), (flatSynthFold,synthFold patch)
    , (flatSynthDrive,synthDrive patch), (flatSynthBias,synthBias patch)
    , (flatSynthSubLevel,synthSubLevel patch), (flatSynthSubRatio,synthSubRatio patch)
    , (flatSynthFormant,synthFormant patch), (flatSynthVowel,synthVowel patch)
    , (flatSynthVowelDepth,synthVowelDepth patch), (flatSynthMotionSkew,synthMotionSkew patch)
    , (flatSynthOscBPm,synthOscBPm patch), (flatSynthRingMix,synthRingMix patch)
    ] $ \(offset,value) -> pokeByteOff track offset value

automationValue :: Ptr Word8 -> Ptr Word8 -> Parameter -> Frame -> Double -> IO Double
automationValue plan track lane frame fallback = do
  value <- withAutomationSegment plan track lane frame fallback $ \left right elapsed width ->
    pure (interpolate left right elapsed width)
  if lane /= WobbleRate then pure value else do
    count <- peekByteOff plan flatTempoCount :: IO Int32
    if count == 0 then pure value else do
      bpm <- tempoAt plan frame
      pure (cyclesPerFrame bpm value)
{-# INLINE automationValue #-}

interpolate :: Double -> Double -> Frame -> Frame -> Double
interpolate left right elapsed width = left + (right-left) * fromIntegral elapsed / fromIntegral width
{-# INLINE interpolate #-}

hasBend :: Ptr Word8 -> IO Bool
hasBend track = (> 0) <$> (peekByteOff track (flatAutomationRanges+8*fromEnum Bend+4) :: IO Int32)
{-# INLINE hasBend #-}

-- Evaluate this audio-rate control once per track, before rendering its voices.
-- The frame belongs to the transport, so a stopped audition holds one value.
fillBendRatios :: Ptr Word8 -> Ptr Word8 -> Ptr Double -> Frame -> Int32 -> Int -> IO ()
fillBendRatios !plan !track !output !frame !mode !count
  | mode == 1 = render 0
  | otherwise = do
      !bend <- automationValue plan track Bend frame 0
      holdBendRatio output (pitchRatio bend) 0 count
  where
    boundary index distance = index + fromIntegral (min (fromIntegral (count-index)) distance)
    render !index
      | index >= count = pure ()
      | otherwise = withAutomationPoints plan track Bend (frame+fromIntegral index) (holdBendRatio output 1 index count) $
          \left right elapsed width -> do
            !first <- peekByteOff left 8
            !lastValue <- peekByteOff right 8
            let !end
                  | left /= right = boundary index (width-elapsed)
                  | elapsed < 0 = boundary index (negate elapsed)
                  | elapsed == 0 = index+1 -- The first point may start a ramp at the next frame.
                  | otherwise = count
            if first == lastValue then holdBendRatio output (pitchRatio first) index end
              else rampBendRatios output first lastValue elapsed width index end
            render end
{-# NOINLINE fillBendRatios #-}

holdBendRatio :: Ptr Double -> Double -> Int -> Int -> IO ()
holdBendRatio !output !value !start !end = write start
  where
    write !index
      | index >= end = pure ()
      | otherwise = pokeElemOff output index value >> write (index+1)
{-# NOINLINE holdBendRatio #-}

rampBendRatios :: Ptr Double -> Double -> Double -> Frame -> Frame -> Int -> Int -> IO ()
rampBendRatios !output !left !right !elapsed !width !start !end = write start elapsed
  where
    write !index !distance
      | index >= end = pure ()
      | otherwise = do
          pokeElemOff output index $! pitchRatio (interpolate left right distance width)
          write (index+1) (distance+1)
{-# NOINLINE rampBendRatios #-}

pitchRatio :: Double -> Double
pitchRatio semitones = 2 ** (semitones / 12)
{-# INLINE pitchRatio #-}

-- Prefix integral of a rate lane in cycles, including constant extrapolation.
-- Used only when starting a chased voice. Playback advances its own phase.
automationIntegral :: Ptr Word8 -> Ptr Word8 -> Frame -> Frame -> Double -> IO Double
automationIntegral plan track start end fallback
  | end <= start = pure 0
  | otherwise = do
      count <- peekByteOff track (flatAutomationRanges+4+fromEnum WobbleRate*8) :: IO Int32
      if count <= 0 then pure (fromIntegral (end-start)*fallback) else do
        startArea <- at start
        endArea <- at end
        pure (endArea-startArea)
  where
    at frame = withAutomationPoints plan track WobbleRate frame (pure 0) $ \left right elapsed width -> do
      rate <- peekByteOff left 8 :: IO Double
      nextRate <- peekByteOff right 8 :: IO Double
      prefix <- peekByteOff left 16 :: IO Double
      let step = fromIntegral elapsed
      count <- peekByteOff plan flatTempoCount :: IO Int32
      let meanRate = rate + 0.5*(nextRate-rate)*step/fromIntegral width
      if count == 0 then pure (prefix + step*meanRate) else do
        tempo <- tempoAt plan frame
        pure (prefix + step*cyclesPerFrame tempo meanRate)
{-# INLINE automationIntegral #-}

withAutomationSegment :: Ptr Word8 -> Ptr Word8 -> Parameter -> Frame -> Double
                      -> (Double -> Double -> Frame -> Frame -> IO Double) -> IO Double
withAutomationSegment plan track lane frame fallback apply =
  withAutomationPoints plan track lane frame (pure fallback) $ \left right elapsed width -> do
    value <- peekByteOff left 8
    next <- peekByteOff right 8
    apply value next elapsed width
{-# INLINE withAutomationSegment #-}

withAutomationPoints :: Ptr Word8 -> Ptr Word8 -> Parameter -> Frame -> IO a
                     -> (Ptr Word8 -> Ptr Word8 -> Frame -> Frame -> IO a) -> IO a
withAutomationPoints plan track lane frame fallback apply = do
  let rangeOffset = flatAutomationRanges+fromEnum lane*8
  count <- peekByteOff track (rangeOffset+4) :: IO Int32
  if count <= 0 then fallback else do
    start <- peekByteOff track rangeOffset :: IO Int32
    offset <- peekByteOff plan flatAutomationOffset :: IO Int64
    let base = plan `plusPtr` (fromIntegral offset + fromIntegral start*automationStride)
        pointAt index = base `plusPtr` (index*automationStride)
        frameAt index = peekByteOff (pointAt index) 0 :: IO Frame
        search !lo !hi
          | hi-lo <= 1 = pure lo
          | otherwise = do
              let middle = (lo+hi) `quot` 2
              time <- frameAt middle
              if time <= frame then search middle hi else search lo middle
        atBoundary index distance = apply (pointAt index) (pointAt index) distance 1
    firstFrame <- frameAt 0
    if frame <= firstFrame then atBoundary 0 (frame-firstFrame) else do
      let lastIndex = fromIntegral count-1
      lastFrame <- frameAt lastIndex
      if frame >= lastFrame then atBoundary lastIndex (frame-lastFrame) else do
        index <- search 0 lastIndex
        leftFrame <- frameAt index
        rightFrame <- frameAt (index+1)
        apply (pointAt index) (pointAt (index+1)) (frame-leftFrame) (rightFrame-leftFrame)
{-# INLINE withAutomationPoints #-}

-- The upper bound returns the first change strictly after the given frame.
withTempoIndex :: Ptr Word8 -> Frame -> (Ptr Word8 -> Int -> Int -> IO a) -> IO a
withTempoIndex plan frame use = do
  count <- peekByteOff plan flatTempoCount :: IO Int32
  offset <- peekByteOff plan flatTempoOffset :: IO Int64
  let base = plan `plusPtr` fromIntegral offset
      search !lo !hi
        | lo >= hi = use base lo (fromIntegral count)
        | otherwise = do
            let middle = (lo+hi) `quot` 2
            time <- peekByteOff base (middle*tempoStride)
            if time <= frame then search (middle+1) hi else search lo middle
  search 0 (fromIntegral count)
{-# INLINE withTempoIndex #-}

tempoAt :: Ptr Word8 -> Frame -> IO Double
tempoAt plan frame = withTempoIndex plan frame $ \base next _ ->
  if next == 0 then peekByteOff plan flatTempo
    else peekByteOff base ((next-1)*tempoStride+8)
{-# INLINE tempoAt #-}

nextTempoFrame :: Ptr Word8 -> Frame -> IO Frame
nextTempoFrame plan frame = withTempoIndex plan frame $ \base next count ->
  if next >= count then pure maxBound else peekByteOff base (next*tempoStride)
{-# INLINE nextTempoFrame #-}

delayAt :: Double -> Double -> Int32
delayAt bpm beats = max 1 (min (fromIntegral delayCapacity)
  (round (beats*60 / bpm * fromIntegral sampleRate)))
{-# INLINE delayAt #-}

planTailFrames :: AudioPlan -> Frame
planTailFrames plan
  | Just _ <- planSilenceFrame plan = 0
  | otherwise = mixerTail + ceiling (maximum (0.1 : map tailSeconds (planTracks plan)) * fromIntegral sampleRate)
  where
    mixerTail = either (const 0) Mix.mixerTailFrames
      (Mix.compileMixer [(trackId t,trackMuted t) | t <- planTracks plan] (planMixer plan))
    slowest = minimum (activeTempos plan)
    tailSeconds track =
      let patch = trackPatch track
          delaySeconds = patchDelayBeats patch * 60 / slowest
          echoes | patchDelaySend patch <= 0 = 0
                 | patchDelayFeedback patch <= 0 = delaySeconds
                 | otherwise = delaySeconds * (1 + ceilingDouble (log 0.000001 / log (patchDelayFeedback patch)))
      in patchRelease patch + echoes + 0.15
    ceilingDouble = fromIntegral . (ceiling :: Double -> Int)
