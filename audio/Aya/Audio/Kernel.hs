{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE NamedFieldPuns #-}
module Aya.Audio.Kernel
  ( Runtime, withRuntime, installPlan, applyCommand, processBlock
  , runtimePosition, runtimePlaying, runtimePeaks, runtimeOverflows, runtimeClips
  , resetRuntime, processTappedBlock, tapCount, trackTap, busTap, rawMasterTap
  , publishMeters
  , VoiceSnapshot(..), voiceSnapshot
  , withOfflineRuntime, captureHistory, historyBound
  ) where

import Aya.Audio.Layout
import qualified Aya.Audio.Checkpoint as Checkpoint
import qualified Aya.Audio.Mix as Mix
import qualified Aya.Audio.Mix.Runtime as Mix
import Aya.Audio.Oscillator (sineSize, sineSample, sineUnit, wrapPhase, advancePhase, polyBlep)
import Aya.Audio.Plan
import qualified Aya.Audio.Types as Audio
import Aya.Audio.Types (Frame, Instrument(Wobble,Synth,Piano,Fracture), Parameter(Gain,Pan,Cutoff,WobbleRate), sampleRate)
import Aya.Audio.Synth (mixSynth, updateSynthControls)
import Aya.Audio.Fracture (mixFracture)
import Aya.Audio.Piano (pianoSample, updatePedal)
import Aya.Audio.Voices (expressiveInstrument, expressiveSample, updateExpression)
import Aya.Audio.Wobble (wobbleSource)
import Control.Exception (bracket)
import Control.Monad (when, zipWithM)
import Data.Bits
import Data.Int
import Data.Word
import Foreign (Ptr, mallocBytes, callocBytes, mallocArray, free, plusPtr, castPtr, fillBytes, copyBytes, moveBytes, nullPtr, peekByteOff, pokeByteOff, peekElemOff, pokeElemOff)

data Runtime = Runtime
  { transport :: !(Ptr Word8)
  , voices :: !(Ptr Word8)
  , tracks :: !(Ptr Word8)
  , delays :: !(Ptr Float)
  , trackSlots :: !(Ptr Int32)
  , installedSlots :: !(Ptr Int32)
  , mixingSlots :: !(Ptr Int32)
  , soundingSlots :: !(Ptr Int32)
  , meters :: !(Ptr Float)
  , mixer :: !Mix.MixRuntime
  , sineTable :: !(Ptr Double)
  }

withRuntime :: (Runtime -> IO a) -> IO a
withRuntime = allocateRuntime PreTouch

-- An audio device benefits from touching every delay page up front. A
-- short offline excerpt may never visit most of the 64 four-second rings.
-- Let the allocator provide zeroed pages without an explicit full sweep.
withOfflineRuntime :: (Runtime -> IO a) -> IO a
withOfflineRuntime = allocateRuntime OnDemand

data DelayMemory = PreTouch | OnDemand

allocateRuntime :: DelayMemory -> (Runtime -> IO a) -> IO a
allocateRuntime policy action =
  bracket (callocBytes transportBytes) free $ \transport ->
  bracket (callocBytes (maxVoices*voiceBytes)) free $ \voices ->
  bracket (callocBytes (maxTracks*stateBytes)) free $ \tracks ->
  bracket allocateDelays free $ \delays ->
  bracket (callocBytes (maxTracks*4)) free $ \trackSlots ->
  bracket (callocBytes (maxTracks*4)) free $ \installedSlots ->
  bracket (callocBytes (maxTracks*4)) free $ \mixingSlots ->
  bracket (callocBytes (maxVoices*4)) free $ \soundingSlots ->
  bracket (callocBytes (tapCount*8)) free $ \meters ->
  Mix.withMixRuntime $ \mixer ->
  bracket (mallocArray (sineSize+1)) free $ \sineTable -> do
    case policy of
      PreTouch -> fillBytes delays 0 delayBytes
      OnDemand -> pure ()
    let initialize !index | index > sineSize = pure ()
                          | otherwise = pokeElemOff sineTable index (sin (2*pi*fromIntegral index/fromIntegral sineSize)) >> initialize (index+1)
    initialize 0
    action Runtime{transport,voices,tracks,delays,trackSlots,sineTable,
                   installedSlots,mixingSlots,soundingSlots,meters,mixer}
  where
    delayBytes = maxTracks*delayCapacity*2*4
    allocateDelays = case policy of
      PreTouch -> mallocBytes delayBytes
      OnDemand -> callocBytes delayBytes

-- A tempo change can expose samples older than the *current* delay. Every
-- slew stays between its endpoints, so the slowest tempo bounds every read.
delayLimits :: PreparedPlan -> [Int]
delayLimits prepared = map (limit . Audio.trackPatch) (Audio.planTracks source)
  where
    source = preparedSource prepared
    slowest = foldl' min (Audio.planTempo source) (map snd (Audio.planTempoEvents source))
    limit patch
      | Audio.patchDelaySend patch == 0 = 0
      | otherwise = fromIntegral (delayAt slowest (Audio.patchDelayBeats patch))

historyBound :: PreparedPlan -> Int
historyBound prepared =
  transportBytes + maxVoices * (voiceBytes+4) +
  sum [stateScratch + 8*limit | limit <- delayLimits prepared] +
  Mix.mixHistoryBound (preparedMixer prepared)

-- Only for a single immutable, non-looping plan. Track assignment, installed
-- order and the sine table come from a fresh install of that very plan.
-- mixingSlots and track scratch are rewritten per span. Meters never feed DSP.
captureHistory :: PreparedPlan -> Runtime -> IO (Checkpoint.Snapshot Runtime)
captureHistory prepared runtime = do
  -- Only the schedule prefix and its named voices are consulted by a
  -- linear bounce. startVoice always initializes a vacant slot in full.
  sounding <- fromIntegral <$> readI (transport runtime) transportVoiceCount
  active <- mapM voiceHistory [0..sounding-1]
  strips <- zipWithM trackHistory [0..] (delayLimits prepared)
  processors <- Mix.mixHistory (preparedMixer prepared) (mixer runtime)
  Checkpoint.capture runtime
    ([Checkpoint.region transport 0 transportBytes,
      Checkpoint.region soundingSlots 0 (sounding * 4)] ++
     active ++ concat strips ++ map (Checkpoint.within mixer) processors)
  where
    voiceHistory index = do
      slot <- fromIntegral <$> peekElemOff (soundingSlots runtime) index
      pure (Checkpoint.region voices (slot * voiceBytes) voiceBytes)
    trackHistory index limit = do
      slot <- fromIntegral <$> peekElemOff (trackSlots runtime) index
      let state = trackState runtime slot
          controls = Checkpoint.region tracks (slot * stateBytes) stateScratch
          segment (first,n) =
            Checkpoint.region delays (8 * (slot * delayCapacity + first)) (8 * n)
      age <- fromIntegral <$> readI state stateDelayAge
      cursor <- fromIntegral <$> readI state stateDelayWrite
      lag <- readD state stateDelayFrames
      -- The next read may move back by one. Every later increase is paid
      -- for by one new write while the ring is live, so no older cell can
      -- be exposed. An empty ring starts a new history.
      let count = min age (min limit (round lag + 1))
      pure (controls : map segment (Checkpoint.ringSlices delayCapacity cursor count))

readD :: Ptr Word8 -> Int -> IO Double
readD = peekByteOff
{-# INLINE readD #-}
writeD :: Ptr Word8 -> Int -> Double -> IO ()
writeD = pokeByteOff
{-# INLINE writeD #-}
readI :: Ptr Word8 -> Int -> IO Int32
readI = peekByteOff
{-# INLINE readI #-}
writeI :: Ptr Word8 -> Int -> Int32 -> IO ()
writeI = pokeByteOff
{-# INLINE writeI #-}
readF :: Ptr Word8 -> Int -> IO Int64
readF = peekByteOff
{-# INLINE readF #-}
writeF :: Ptr Word8 -> Int -> Int64 -> IO ()
writeF = pokeByteOff
{-# INLINE writeF #-}
readId :: Ptr Word8 -> Int -> IO Word64
readId = peekByteOff
{-# INLINE readId #-}
writeId :: Ptr Word8 -> Int -> Word64 -> IO ()
writeId = pokeByteOff
{-# INLINE writeId #-}

voiceAt :: Runtime -> Int -> Ptr Word8
voiceAt Runtime{voices} index = voices `plusPtr` (index*voiceBytes)
{-# INLINE voiceAt #-}
trackState :: Runtime -> Int -> Ptr Word8
trackState Runtime{tracks} index = tracks `plusPtr` (index*stateBytes)
{-# INLINE trackState #-}

runtimePosition :: Runtime -> IO Frame
runtimePosition Runtime{transport} = readF transport transportFrame
runtimePlaying :: Runtime -> IO Bool
runtimePlaying Runtime{transport} = (==1) <$> readI transport transportMode
runtimePeaks :: Runtime -> IO (Double,Double)
runtimePeaks Runtime{transport} = (,) <$> readD transport transportPeakL <*> readD transport transportPeakR
runtimeOverflows :: Runtime -> IO Int64
runtimeOverflows Runtime{transport} = readF transport transportOverflows
runtimeClips :: Runtime -> IO Int64
runtimeClips Runtime{transport} = readF transport transportClips

data VoiceSnapshot = VoiceSnapshot
  { snapshotAge :: !Frame
  , snapshotGate :: !Frame
  , snapshotPhase :: !Double
  , snapshotFrequency :: !Double
  , snapshotReleaseAge :: !Frame
  , snapshotEnvelope :: !Double
  , snapshotSamplePosition :: !Double
  } deriving (Eq,Show)

voiceSnapshot :: Runtime -> Word64 -> IO (Maybe VoiceSnapshot)
voiceSnapshot runtime identity = find 0
  where
    find !index
      | index >= maxVoices = pure Nothing
      | otherwise = do
          let voice = voiceAt runtime index
          active <- readI voice voiceActive
          found <- readId voice voiceId
          if active /= 0 && found == identity then
            Just <$> (VoiceSnapshot <$> readF voice voiceAge <*> readF voice voiceGateFrames <*>
              readD voice voicePhase <*> readD voice voiceFrequency <*> readF voice voiceReleaseAge <*> readD voice voiceEnvelopeLevel <*> readD voice voiceSamplePosition)
            else find (index+1)

resetRuntime :: Runtime -> IO ()
resetRuntime runtime@Runtime{transport} = do
  beginTransition transport
  Mix.resetMix (mixer runtime)
  fillBytes (meters runtime) 0 (tapCount*8)
  writeI transport transportVoiceCount 0
  fillBytes (voices runtime) 0 (maxVoices*voiceBytes)
  let clearTrack !index
        | index >= maxTracks = pure ()
        | otherwise = do
            let state = trackState runtime index
            writeI state stateDelayWrite 0; writeI state stateDelayAge 0
            writeI state stateVoiceCount 0
            writeI state stateSilentWrites 0
            clearTrack (index+1)
  clearTrack 0

beginTransition :: Ptr Word8 -> IO ()
beginTransition transport = do
  readD transport transportLastL >>= writeD transport transportTransitionL
  readD transport transportLastR >>= writeD transport transportTransitionR
  writeD transport transportFade 0
{-# INLINE beginTransition #-}

installPlan :: Runtime -> Ptr Word8 -> IO ()
installPlan runtime@Runtime{trackSlots,transport} plan = do
  count <- readI plan flatTrackCount
  position <- readF transport transportFrame
  bpm <- tempoAt plan position
  graphChanged <- Mix.installMix (mixer runtime) (mixPlanAt plan)
  when graphChanged (beginTransition transport)
  buses <- Mix.mixBusCount (mixPlanAt plan)
  writeI transport transportBusCount (fromIntegral buses)
  writeI transport transportTrackCount count
  fillBytes (meters runtime) 0 (tapCount*8)
  let markInactive !slot
        | slot >= maxTracks = pure ()
        | otherwise = writeI (trackState runtime slot) stateActive 0 >> markInactive (slot+1)
      findExisting !identity !slot
        | slot >= maxTracks = pure (-1)
        | otherwise = do
            found <- readId (trackState runtime slot) stateTrackId
            if found == identity then pure slot else findExisting identity (slot+1)
      findVacant !slot
        | slot >= maxTracks = pure (-1)
        | otherwise = do
            active <- readI (trackState runtime slot) stateActive
            identity <- readId (trackState runtime slot) stateTrackId
            retained <- if identity == 0 then pure False else trackPresent identity 0
            if active == 0 && not retained then pure slot else findVacant (slot+1)
      trackPresent !identity !index
        | index >= fromIntegral count = pure False
        | otherwise = do
            found <- readId (trackAt plan index) flatTrackId
            if found == identity then pure True else trackPresent identity (index+1)
      assign !index
        | index >= fromIntegral count = pure ()
        | otherwise = do
            let track = trackAt plan index
            identity <- readId track flatTrackId
            existing <- findExisting identity 0
            slot <- if existing >= 0 then pure existing else findVacant 0
            when (slot >= 0) $ do
              let state = trackState runtime slot
              previousInstrument <- readI state stateInstrument
              instrument <- readI track flatInstrument
              delayFrames <- delayAt bpm <$> readD track flatDelayBeats
              when (existing < 0) $ do
                previousId <- readId state stateTrackId
                when (previousId /= 0) (beginTransition transport)
                fillBytes state 0 stateBytes
                writeId state stateTrackId identity
                gain <- readD track flatGain; pan <- readD track flatPan; cutoff <- readD track flatCutoff
                muted <- readI track flatMuted
                writeD state stateGain (if muted /= 0 then 0 else gain)
                writeD state statePan pan
                let g = tan (pi*cutoff/fromIntegral sampleRate)
                writeD state stateFilterG g
                writeD state stateTargetFilterG g
                writeD state stateTargetGain (if muted /= 0 then 0 else gain)
                writeD state stateTargetPan pan
                resonance <- readD track flatResonance
                writeD state stateFilterDamping (2-1.9*resonance)
                writeD state stateDelayFrames (fromIntegral delayFrames)
              writeI state stateDelayTarget delayFrames
              writeI state stateVoiceCount 0
              let synthChanged = existing >= 0 && previousInstrument /= instrument
                    && (previousInstrument >= synthOrdinal || instrument >= synthOrdinal)
              writeI state stateInstrument instrument
              bent <- hasBend track
              writeI state stateBendEnabled (if bent then 1 else 0)
              when synthChanged (beginTransition transport)
              updateVoiceControls plan track state instrument position
              writeI state statePlanIndex (fromIntegral index); writeI state stateActive 1
              pokeElemOff trackSlots index (fromIntegral slot)
            assign (index+1)
      -- A slot may have been reused by a completely different track. Check
      -- the stable ID before inheriting a release or an audition in that slot.
      migrate voice = do
        slot <- readI voice voiceTrackSlot
        oldTrack <- readId voice voiceTrackId
        let state = trackState runtime (fromIntegral slot)
        active <- readI state stateActive
        assigned <- readId state stateTrackId
        let retained = active /= 0 && oldTrack == assigned
        kind <- readI voice voiceOrigin
        if kind /= 0 then pure retained else do
          identity <- readId voice voiceId
          noteIndex <- lookupNote plan identity
          if noteIndex < 0 then when retained (forceRelease voice) >> pure retained else do
            note <- noteAt plan noteIndex
            start <- readF note flatNoteStart; end <- readF note flatNoteEnd
            age <- readF voice voiceAge
            newTrack <- readI note flatNoteTrack
            newSlot <- peekElemOff trackSlots (fromIntegral newTrack)
            writeI voice voiceTrackSlot newSlot
            readId (trackAt plan (fromIntegral newTrack)) flatTrackId >>= writeId voice voiceTrackId
            if start <= position && position < end
              then writeF voice voiceGateFrames (age+end-position)
              else forceRelease voice
            readD note flatNoteFrequency >>= writeD voice voiceTargetFrequency
            readD note flatNoteVelocity >>= writeD voice voiceVelocity
            pure True
      migrateVoices !index !kept
        | index >= maxVoices = writeI transport transportVoiceCount (fromIntegral kept)
        | otherwise = do
            let voice = voiceAt runtime index
            active <- readI voice voiceActive
            keep <- if active == 0 then pure False else migrate voice
            if not keep then do
              writeI voice voiceActive 0
              migrateVoices (index+1) kept
            else do
              slot <- readI voice voiceTrackSlot
              let state = trackState runtime (fromIntegral slot)
              previous <- readI voice voiceInstrument
              instrument <- readI state stateInstrument
              when (previous /= instrument && (previous >= synthOrdinal || instrument >= synthOrdinal)) $ do
                fillBytes (voice `plusPtr` voiceSynth) 0 (voiceOnsetFrame-voiceSynth)
                beginTransition transport
              writeI voice voiceInstrument instrument
              adjustVoiceCount state 1
              pokeElemOff (soundingSlots runtime) kept (fromIntegral index)
              migrateVoices (index+1) (kept+1)
      collectTracks !slot !kept !retired
        | slot >= maxTracks = pure retired
        | otherwise = do
            let state = trackState runtime slot
            active <- readI state stateActive
            identity <- readId state stateTrackId
            if active == 0 then do
              writeId state stateTrackId 0
              collectTracks (slot+1) kept (retired || identity /= 0)
            else do
              pokeElemOff (installedSlots runtime) kept (fromIntegral slot)
              collectTracks (slot+1) (kept+1) retired
  markInactive 0
  assign 0
  migrateVoices 0 0
  retired <- collectTracks 0 0 False
  when retired (beginTransition transport)
  next <- lowerBoundNote plan position
  writeI transport transportNextNote (fromIntegral next)
  mode <- readI transport transportMode
  when (mode == 1) (chaseNotes runtime plan position)

lowerBoundNote :: Ptr Word8 -> Frame -> IO Int
lowerBoundNote plan frame = do
  count <- readI plan flatNoteCount
  let search !lo !hi
        | lo >= hi = pure lo
        | otherwise = do
            let middle = (lo+hi) `quot` 2
            pointer <- noteAt plan middle
            start <- readF pointer flatNoteStart
            if start < frame then search (middle+1) hi else search lo middle
  search 0 (fromIntegral count)

forceRelease :: Ptr Word8 -> IO ()
forceRelease voice = do
  released <- readF voice voiceReleaseAge
  when (released < 0) $ do
    readD voice voiceEnvelopeLevel >>= writeD voice voiceReleaseLevel
    writeF voice voiceReleaseAge 0

applyCommand :: Runtime -> Ptr Word8 -> Int32 -> Word64 -> Double -> Double -> Double -> Word64 -> IO ()
applyCommand runtime@Runtime{transport} plan command trackIdentity first second third identity = case command of
  1 -> do
    lengthFrames <- readF plan flatLength
    frame <- readF transport transportFrame
    when (frame >= lengthFrames) (writeF transport transportFrame 0 >> resetRuntime runtime)
    writeI transport transportMode 1
    position <- readF transport transportFrame
    lowerBoundNote plan position >>= writeI transport transportNextNote . fromIntegral
    chaseNotes runtime plan position
  2 -> writeI transport transportMode 0 >> resetRuntime runtime
  3 -> do
    writeI transport transportMode 0; writeF transport transportFrame 0; writeI transport transportNextNote 0
    resetRuntime runtime
  4 -> do
    lengthFrames <- readF plan flatLength
    let frame = max 0 (min lengthFrames (round first))
    resetRuntime runtime
    writeF transport transportFrame frame
    lowerBoundNote plan frame >>= writeI transport transportNextNote . fromIntegral
    mode <- readI transport transportMode
    when (mode == 1) (chaseNotes runtime plan frame)
  5 -> addAudition runtime plan trackIdentity identity first second (max 1 (round third))
  6 -> resetRuntime runtime
  8 -> addAudition runtime plan trackIdentity identity first second maxBound
  9 -> releaseKey 0
  _ -> pure ()
  where
    releaseKey !index
      | index >= maxVoices = pure ()
      | otherwise = do
          let voice = voiceAt runtime index
          found <- readId voice voiceId
          kind <- readI voice voiceOrigin
          when (found == identity && kind == 1) (forceRelease voice)
          releaseKey (index+1)

addAudition :: Runtime -> Ptr Word8 -> Word64 -> Word64 -> Double -> Double -> Frame -> IO ()
addAudition runtime plan identity eventIdentity frequency velocity duration = do
  mode <- readI (transport runtime) transportMode
  cue <- readF plan flatSilenceFrame
  when (mode == 2 && cue >= 0) $ do
    resetRuntime runtime
    writeI (transport runtime) transportMode 0
  count <- readI plan flatTrackCount
  let findTrack !index
        | index >= fromIntegral count = pure ()
        | otherwise = do
            found <- readId (trackAt plan index) flatTrackId
            if found == identity then do
              slot <- peekElemOff (trackSlots runtime) index
              startVoice runtime eventIdentity (fromIntegral slot) 1 duration 0 frequency velocity
            else findTrack (index+1)
  findTrack 0

chaseNotes :: Runtime -> Ptr Word8 -> Frame -> IO ()
chaseNotes runtime plan frame = do
  offset <- readF plan flatIntervalsOffset
  count <- readI plan flatNoteCount
  let tree = castPtr (plan `plusPtr` fromIntegral offset) :: Ptr Int64
      visit !node !start !width = do
        latestEnd <- peekElemOff tree node
        when (latestEnd > frame && start < fromIntegral count) $
          if width == 1 then do
            note <- noteAt plan start
            onset <- readF note flatNoteStart
            when (onset < frame) (triggerNote runtime plan note (frame-onset))
          else do
            let half = width `quot` 2
            visit (node*2) start half
            middle <- noteAt plan (min (fromIntegral count-1) (start+half))
            middleStart <- readF middle flatNoteStart
            when (middleStart <= frame) (visit (node*2+1) (start+half) half)
  when (count > 0) (visit 1 0 maxNotes)

triggerNote :: Runtime -> Ptr Word8 -> Ptr Word8 -> Frame -> IO ()
triggerNote runtime _plan note age = do
  identity <- readId note flatNoteId
  trackIndex <- readI note flatNoteTrack
  slot <- peekElemOff (trackSlots runtime) (fromIntegral trackIndex)
  start <- readF note flatNoteStart; end <- readF note flatNoteEnd
  frequency <- readD note flatNoteFrequency; velocity <- readD note flatNoteVelocity
  when (velocity > 0) (startVoice runtime identity (fromIntegral slot) 0 (end-start) age frequency velocity)

adjustVoiceCount :: Ptr Word8 -> Int32 -> IO ()
adjustVoiceCount state delta = do
  n <- readI state stateVoiceCount
  writeI state stateVoiceCount (n+delta)
{-# INLINE adjustVoiceCount #-}

-- The schedule contains exactly the active physical slot numbers in ascending
-- order. Insertion is an event cost. Stable summation order is audible through
-- nonlinear inserts and also makes partitioned bounces bit reproducible.
startVoice :: Runtime -> Word64 -> Int -> Int32 -> Frame -> Frame -> Double -> Double -> IO ()
startVoice runtime@Runtime{transport,soundingSlots} identity slot kind duration age frequency velocity = do
  count <- fromIntegral <$> readI transport transportVoiceCount
  let find !cursor !vacant
        | cursor >= count =
            if count >= maxVoices then do
              overflows <- readF transport transportOverflows
              writeF transport transportOverflows (overflows+1)
            else do
              let insertion = soundingSlots `plusPtr` (vacant*4)
              when (vacant < count) (moveBytes (insertion `plusPtr` 4) insertion ((count-vacant)*4))
              pokeElemOff soundingSlots vacant (fromIntegral vacant)
              writeI transport transportVoiceCount (fromIntegral (count+1))
              initialize (voiceAt runtime vacant)
        | otherwise = do
            index <- fromIntegral <$> peekElemOff soundingSlots cursor
            let voice = voiceAt runtime index
            found <- readId voice voiceId
            origin <- readI voice voiceOrigin
            if found == identity && kind == origin then do
              releasing <- readF voice voiceReleaseAge
              existingAge <- readF voice voiceAge
              existingGate <- readF voice voiceGateFrames
              when (releasing >= 0 || existingAge >= existingGate) $ do
                previous <- readI voice voiceTrackSlot
                adjustVoiceCount (trackState runtime (fromIntegral previous)) (-1)
                initialize voice
            else find (cursor+1) (if index == vacant then vacant+1 else vacant)
  find 0 0
  where
    initialize voice = do
      let state = trackState runtime slot
      adjustVoiceCount state 1
      fillBytes voice 0 voiceBytes
      writeId voice voiceId identity
      readId state stateTrackId >>= writeId voice voiceTrackId
      readI state stateInstrument >>= writeI voice voiceInstrument
      writeI voice voiceActive 1; writeI voice voiceTrackSlot (fromIntegral slot); writeI voice voiceOrigin kind
      writeF voice voiceGateFrames duration; writeF voice voiceAge age
      position <- readF transport transportFrame
      writeF voice voiceOnsetFrame (position-age)
      writeD voice voiceFrequency frequency; writeD voice voiceTargetFrequency frequency
      writeD voice voiceVelocity velocity
      let mixedSeed = identity `xor` 0x9e3779b97f4a7c15
      writeId voice voiceNoiseSeed (if mixedSeed == 0 then 1 else mixedSeed)
      writeF voice voiceReleaseAge (-1)
      -- A chased note seeds its modulation from elapsed note frames on first use.
      writeD voice voiceWobblePhase (-1)
      writeD voice voiceSamplePosition (fromIntegral age)
      let phase = wrapPhase (fromIntegral age*frequency/fromIntegral sampleRate)
      writeD voice voicePhase phase; writeD voice voiceSecondPhase (wrapPhase (phase*1.003)); writeD voice voiceThirdPhase (wrapPhase (phase*0.997))

-- Offline channels are a nullable pointer table. The live path supplies no
-- table. Master is always written directly to the output buffer.
type Taps = Ptr (Ptr Float)

rawMasterTap, tapCount :: Int
rawMasterTap = 0
tapCount = 1 + maxTracks + Mix.maxMixBuses

trackTap, busTap :: Int -> Int
trackTap index = 1 + index
busTap index = 1 + maxTracks + index

writeTap :: Taps -> Int -> Int -> Double -> Double -> IO ()
writeTap table channel index left right = when (table /= nullPtr) $ do
  pointer <- peekElemOff table channel
  when (pointer /= nullPtr) $ do
    pokeElemOff pointer (2*index) (realToFrac left)
    pokeElemOff pointer (2*index+1) (realToFrac right)
{-# INLINE writeTap #-}

recordStrip :: Runtime -> Taps -> Int -> Int -> Double -> Double -> IO ()
recordStrip Runtime{meters} table channel index left right = do
  oldL <- peekElemOff meters (2*channel)
  oldR <- peekElemOff meters (2*channel+1)
  pokeElemOff meters (2*channel) (max oldL (realToFrac (abs left)))
  pokeElemOff meters (2*channel+1) (max oldR (realToFrac (abs right)))
  writeTap table channel index left right
{-# INLINE recordStrip #-}

-- Buffer peak with a display decay, separate from DSP feedback/state.
decayMeters :: Runtime -> Int -> IO ()
decayMeters Runtime{meters,transport} frames = do
  tracksN <- readI transport transportTrackCount
  busesN <- readI transport transportBusCount
  let !fall = exp (negate (fromIntegral frames) / (0.3*fromIntegral sampleRate))
      decay !index !limit
        | index >= limit = pure ()
        | otherwise = do
            previous <- peekElemOff meters index
            pokeElemOff meters index (if previous < 1e-8 then 0 else previous*fall)
            decay (index+1) limit
  decay (2*trackTap 0) (2*trackTap (fromIntegral tracksN))
  decay (2*busTap 0) (2*busTap (fromIntegral busesN))
{-# INLINE decayMeters #-}

publishMeters :: Runtime -> Ptr Word8 -> IO ()
publishMeters Runtime{meters,transport} page = do
  tracksN <- readI transport transportTrackCount
  busesN <- readI transport transportBusCount
  writeI page sharedTrackCount tracksN
  writeI page sharedBusCount busesN
  copyBytes (page `plusPtr` sharedTrackPeaks) (meters `plusPtr` (trackTap 0*8)) (fromIntegral tracksN*8)
  copyBytes (page `plusPtr` sharedBusPeaks) (meters `plusPtr` (busTap 0*8)) (fromIntegral busesN*8)

processBlock :: Runtime -> Ptr Word8 -> Ptr Float -> Int -> IO ()
processBlock runtime plan output frames = processTappedBlock runtime plan output frames nullPtr
{-# INLINE processBlock #-}

processTappedBlock :: Runtime -> Ptr Word8 -> Ptr Float -> Int -> Taps -> IO ()
processTappedBlock runtime@Runtime{transport} plan output frameCount taps = do
  writeD transport transportPeakL 0; writeD transport transportPeakR 0
  decayMeters runtime frameCount
  routed <- Mix.mixEnabled (mixPlanAt plan)
  master <- readD plan flatMaster
  silence <- readF plan flatSilenceFrame
  tempoCount <- readI plan flatTempoCount
  let spans !offset
        | offset >= frameCount = pure ()
        | otherwise = do
            frame <- prepareFrame runtime plan
            mode <- readI transport transportMode
            tick <- readI transport transportControlTick
            let toControl = controlPeriod - (fromIntegral tick .&. (controlPeriod-1))
                remaining = min (frameCount-offset) toControl
            bpm <- if tempoCount == 0 then readD plan flatTempo else tempoAt plan frame
            previous <- readD transport transportTempo
            when (toControl == controlPeriod || previous /= bpm) $ do
              updateControls runtime plan frame bpm
              writeD transport transportTempo bpm
            width <- if mode /= 1 then pure remaining else
              spanWidth runtime plan frame remaining tempoCount
            mixing <- prepareTracks runtime plan frame mode width
            renderVoices runtime plan width
            let mix !index
                  | index >= width = pure ()
                  | otherwise = do
                      let cursor = if mode == 1 then frame+fromIntegral index else frame
                          !fade = if silence < 0 || mode == 0 || cursor <= silence-240 then 1
                                  else if cursor >= silence then 0 else fromIntegral (silence-cursor)/240
                      writeFrame runtime plan output taps routed master fade mixing index (offset+index)
                      mix (index+1)
            mix 0
            writeI transport transportControlTick (tick+fromIntegral width)
            when (mode == 1) (writeF transport transportFrame (frame+fromIntegral width))
            spans (offset+width)
  spans 0
{-# NOINLINE processTappedBlock #-}

spanWidth :: Runtime -> Ptr Word8 -> Frame -> Int -> Int32 -> IO Int
spanWidth Runtime{transport} plan frame limit tempoCount = do
  end <- readF plan flatLength
  loopEnd <- readF plan flatLoopEnd
  next <- readI transport transportNextNote
  count <- readI plan flatNoteCount
  onset <- if next >= count then pure end
           else noteAt plan (fromIntegral next) >>= \note -> readF note flatNoteStart
  tempoEdge <- if tempoCount == 0 then pure end else nextTempoFrame plan frame
  let boundary = min tempoEdge (min onset (if loopEnd > frame then loopEnd else end))
  pure (max 1 (min limit (fromIntegral (boundary-frame))))
{-# INLINE spanWidth #-}

writeFrame :: Runtime -> Ptr Word8 -> Ptr Float -> Taps -> Bool -> Double -> Double
           -> Int -> Int -> Int -> IO ()
writeFrame runtime@Runtime{transport} plan output taps routed master fade mixing index dest = do
  Stereo left right <- mixTracks runtime plan taps routed fade mixing index dest
  ramp <- readD transport transportFade
  let nextRamp = min 1 (ramp + 1/128)
  transitionLeft <- readD transport transportTransitionL
  transitionRight <- readD transport transportTransitionR
  let rawLeft = if fade == 0 then 0 else (left*master*nextRamp+transitionLeft*(1-nextRamp))*fade
      rawRight = if fade == 0 then 0 else (right*master*nextRamp+transitionRight*(1-nextRamp))*fade
      safeLeft = finiteClip rawLeft
      safeRight = finiteClip rawRight
  writeTap taps rawMasterTap dest rawLeft rawRight
  pokeElemOff output (dest*2) (realToFrac safeLeft)
  pokeElemOff output (dest*2+1) (realToFrac safeRight)
  writeD transport transportLastL safeLeft
  writeD transport transportLastR safeRight
  peakLeft <- readD transport transportPeakL; peakRight <- readD transport transportPeakR
  writeD transport transportPeakL (max peakLeft (abs rawLeft)); writeD transport transportPeakR (max peakRight (abs rawRight))
  when (abs rawLeft > 1 || abs rawRight > 1) $ do
    clipped <- readF transport transportClips
    let clippedChannels = (if abs rawLeft > 1 then 1 else 0) + (if abs rawRight > 1 then 1 else 0)
    writeF transport transportClips (clipped+clippedChannels)
  writeD transport transportFade nextRamp
{-# INLINE writeFrame #-}

prepareFrame :: Runtime -> Ptr Word8 -> IO Frame
prepareFrame runtime@Runtime{transport} plan = do
  mode <- readI transport transportMode
  frame <- readF transport transportFrame
  if mode /= 1 then pure frame else do
    loopStart <- readF plan flatLoopStart; loopEnd <- readF plan flatLoopEnd
    lengthFrames <- readF plan flatLength
    position <- if loopStart >= 0 && frame >= loopEnd then do
                  resetRuntime runtime
                  writeF transport transportFrame loopStart
                  lowerBoundNote plan loopStart >>= writeI transport transportNextNote . fromIntegral
                  chaseNotes runtime plan loopStart
                  pure loopStart
                else pure frame
    if position >= lengthFrames then writeI transport transportMode 2 >> pure lengthFrames else do
      count <- readI plan flatNoteCount
      next <- readI transport transportNextNote
      let trigger !index
            | index >= fromIntegral count = pure index
            | otherwise = do
                note <- noteAt plan index
                onset <- readF note flatNoteStart
                if onset <= position then triggerNote runtime plan note (position-onset) >> trigger (index+1)
                  else pure index
      after <- trigger (fromIntegral next)
      writeI transport transportNextNote (fromIntegral after)
      pure position
{-# INLINE prepareFrame #-}

updateControls :: Runtime -> Ptr Word8 -> Frame -> Double -> IO ()
updateControls runtime plan frame bpm = do
  count <- readI plan flatTrackCount
  let walk !index
        | index >= fromIntegral count = pure ()
        | otherwise = do
            slot <- peekElemOff (trackSlots runtime) index
            let state = trackState runtime (fromIntegral slot)
                track = trackAt plan index
            gain <- readD track flatGain; pan <- readD track flatPan; cutoff <- readD track flatCutoff
            !targetGain <- automationValue plan track Gain frame gain
            !targetPan <- automationValue plan track Pan frame pan
            !targetCutoff <- automationValue plan track Cutoff frame cutoff
            muted <- readI track flatMuted
            writeD state stateTargetGain (if muted /= 0 then 0 else targetGain)
            writeD state stateTargetPan targetPan
            writeD state stateTargetFilterG (tan (pi*targetCutoff/fromIntegral sampleRate))
            resonance <- readD track flatResonance
            writeD state stateFilterDamping (2-1.9*resonance)
            delayBeats <- readD track flatDelayBeats
            writeI state stateDelayTarget (delayAt bpm delayBeats)
            instrument <- readI state stateInstrument
            updateVoiceControls plan track state instrument frame
            walk (index+1)
  walk 0
{-# INLINE updateControls #-}

updateVoiceControls :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Int32 -> Frame -> IO ()
updateVoiceControls plan track state instrument frame = do
  let hasSynth = instrument == synthOrdinal || instrument == fractureOrdinal
  when (instrument == wobbleOrdinal || hasSynth) $ do
    fallback <- readD track flatWobbleStep
    automationValue plan track WobbleRate frame fallback >>= writeD state stateWobbleStep
  when hasSynth (updateSynthControls plan track state frame)
  when (instrument == pianoOrdinal) (updatePedal plan track state frame)
  when (expressiveInstrument instrument) (updateExpression plan track state frame)
{-# INLINE updateVoiceControls #-}

sampleScratch :: Ptr Word8 -> Int -> Ptr Word8
sampleScratch state index = state `plusPtr` (stateScratch + index*scratchStride)
{-# INLINE sampleScratch #-}

-- A quiet gap in an echo is not an empty delay. Without voices or pending
-- writes only the control recurrences can affect a future onset. Iterate
-- exactly until the old floating-point recurrence reaches its fixed point.
advanceSilent :: Ptr Word8 -> Int -> IO ()
advanceSilent state width = do
  let slew current target = do
        goal <- readD state target
        let step !n !value
              | n <= 0 = pure value
              | otherwise =
                  let next = value+0.004*(goal-value)
                  in if next == value then pure value else step (n-1) next
        readD state current >>= step width >>= writeD state current
      {-# INLINE slew #-}
  slew stateGain stateTargetGain
  slew statePan stateTargetPan
  slew stateFilterG stateTargetFilterG
  delay <- readD state stateDelayFrames
  target <- readI state stateDelayTarget
  -- Delay target and position are integral frame counts throughout the slew.
  let distance = fromIntegral width
  writeD state stateDelayFrames (delay + max (-distance) (min distance (fromIntegral target-delay)))
{-# INLINE advanceSilent #-}

prepareTracks :: Runtime -> Ptr Word8 -> Frame -> Int32 -> Int -> IO Int
prepareTracks runtime@Runtime{transport,installedSlots,mixingSlots} plan frame mode width = do
  count <- readI transport transportTrackCount
  let collect !index !needed
        | index >= fromIntegral count = pure needed
        | otherwise = do
            slot <- peekElemOff installedSlots index
            let state = trackState runtime (fromIntegral slot)
            voicesN <- readI state stateVoiceCount
            delayAge <- readI state stateDelayAge
            if voicesN == 0 && delayAge == 0
              then advanceSilent state width >> collect (index+1) needed
              else do
                pokeElemOff mixingSlots needed slot
                when (voicesN > 0) $ do
                  bent <- readI state stateBendEnabled
                  when (bent /= 0) $ do
                    trackIndex <- readI state statePlanIndex
                    let track = trackAt plan (fromIntegral trackIndex)
                    fillBendRatios plan track (bendScratch state) frame mode width
                g <- readD state stateFilterG; targetG <- readD state stateTargetFilterG
                let initialize !k !currentG
                      | k >= width = writeD state stateFilterG currentG
                      | otherwise = do
                          let scratch = sampleScratch state k
                          writeD scratch scratchFilterG currentG
                          writeD scratch scratchL 0; writeD scratch scratchR 0
                          initialize (k+1) (currentG+0.004*(targetG-currentG))
                initialize 0 g
                collect (index+1) (needed+1)
  collect 0 0
{-# INLINE prepareTracks #-}

bendScratch :: Ptr Word8 -> Ptr Double
bendScratch state = castPtr (state `plusPtr` stateBendScratch)
{-# INLINE bendScratch #-}

renderVoices :: Runtime -> Ptr Word8 -> Int -> IO ()
renderVoices runtime@Runtime{transport,soundingSlots} plan width = do
  count <- readI transport transportVoiceCount
  let visit !index !kept
        | index >= fromIntegral count = writeI transport transportVoiceCount (fromIntegral kept)
        | otherwise = do
            number <- peekElemOff soundingSlots index
            let voice = voiceAt runtime (fromIntegral number)
            renderVoice runtime plan voice width
            active <- readI voice voiceActive
            if active == 0 then visit (index+1) kept else do
              when (index /= kept) (pokeElemOff soundingSlots kept number)
              visit (index+1) (kept+1)
  visit 0 0
{-# INLINE renderVoices #-}

-- A voice owns the only state that can change while traversing this span.
-- The per-track filter trajectory is staged once, before summation. This
-- preserves the original sample order even when the host splits a span.
renderVoice :: Runtime -> Ptr Word8 -> Ptr Word8 -> Int -> IO ()
renderVoice runtime plan voice width = do
  slot <- readI voice voiceTrackSlot
  let state = trackState runtime (fromIntegral slot)
  trackIndex <- readI state statePlanIndex
  let track = trackAt plan (fromIntegral trackIndex)
  firstAge <- readF voice voiceAge; duration <- readF voice voiceGateFrames
  forcedRelease <- readF voice voiceReleaseAge
  frozenLevel <- readD voice voiceReleaseLevel
  releaseFrames <- readD track flatReleaseFrames; attackFrames <- readD track flatAttackFrames
  frequency <- readD voice voiceFrequency; targetFrequency <- readD voice voiceTargetFrequency
  velocity <- readD voice voiceVelocity
  tone <- readD track flatTone
  instrument <- readI track flatInstrument
  bent <- (/= 0) <$> readI state stateBendEnabled
  damping <- readD state stateFilterDamping
  -- A held audition uses maxBound as its gate. Avoid adding a release to it.
  let remaining | forcedRelease >= 0 = ceiling releaseFrames - forcedRelease
                | duration >= firstAge + fromIntegral width = fromIntegral width + 1
                | otherwise = duration-firstAge + ceiling releaseFrames
      count = max 0 (min width (fromIntegral remaining))
      ended = remaining <= fromIntegral width
  lowL <- readD voice voiceFilterLowL; lowR <- readD voice voiceFilterLowR
  bandL <- readD voice voiceFilterBandL; bandR <- readD voice voiceFilterBandR
  let !mono = instrument < 8 && instrument /= 1 && lowL == lowR && bandL == bandR
      frames !index !currentFrequency
        | index >= count = do
            writeD voice voiceFrequency currentFrequency
            writeF voice voiceAge (firstAge+fromIntegral count)
            when (forcedRelease >= 0) (writeF voice voiceReleaseAge (forcedRelease+fromIntegral count))
            when mono $ do
              readD voice voiceFilterLowL >>= writeD voice voiceFilterLowR
              readD voice voiceFilterBandL >>= writeD voice voiceFilterBandR
            when ended $ do
              writeI voice voiceActive 0
              adjustVoiceCount state (-1)
        | otherwise = do
            let age = firstAge+fromIntegral index
                releaseAge = if forcedRelease >= 0 then forcedRelease+fromIntegral index else max 0 (age-duration)
                heldLevel = min 1 (fromIntegral (min (age+1) duration)/attackFrames)
                releaseLevel = if forcedRelease >= 0 then frozenLevel else heldLevel
                !envelope = if releaseAge == 0 then releaseLevel
                            else releaseLevel * max 0 (1-fromIntegral releaseAge/releaseFrames)
                !nextFrequency = currentFrequency + 0.003*(targetFrequency-currentFrequency)
                scratch = sampleScratch state index
                mix voiceLeft voiceRight = do
                  left <- readD scratch scratchL; right <- readD scratch scratchR
                  writeD scratch scratchL (left+voiceLeft); writeD scratch scratchR (right+voiceRight)
            -- Keep note retuning and the independent track bend separate.
            !pitch <- if bent then do
              ratio <- peekElemOff (bendScratch state) index
              pure (min 20000 (nextFrequency*ratio))
              else pure nextFrequency
            case instrument of
              kind | kind == synthOrdinal -> do
                mixSynth (sineTable runtime) plan track state scratch (voice `plusPtr` voiceSynth) age pitch envelope velocity
              kind | kind == fractureOrdinal -> do
                mixFracture (sineTable runtime) plan track state scratch voice age pitch envelope velocity
              kind | kind == wobbleOrdinal -> do
                (root,body) <- renderWobble runtime plan track state voice age pitch tone
                g <- readD scratch scratchFilterG
                let low = root*envelope*velocity
                    mids = body*envelope*velocity
                bodyLeft <- filterSample voice voiceFilterLowL voiceFilterBandL g (sqrt 2) mids
                bodyRight <- filterSample voice voiceFilterLowR voiceFilterBandR g (sqrt 2) mids
                mix (low+bodyLeft) (low+bodyRight)
              _ -> do
                (sourceLeft,sourceRight) <- instrumentSample runtime plan track state voice instrument age releaseAge pitch tone
                g <- readD scratch scratchFilterG
                filteredLeft <- filterSample voice voiceFilterLowL voiceFilterBandL g damping (sourceLeft*envelope*velocity)
                filteredRight <- if mono then pure filteredLeft else
                  filterSample voice voiceFilterLowR voiceFilterBandR g damping (sourceRight*envelope*velocity)
                mix filteredLeft filteredRight
            writeD voice voiceEnvelopeLevel envelope
            frames (index+1) nextFrequency
  if not bent && continuous instrument && frequency == targetFrequency && forcedRelease < 0
      && firstAge+fromIntegral width <= duration && fromIntegral (firstAge+1) >= attackFrames
    then do
      sustain runtime state voice width instrument frequency tone velocity damping
      writeF voice voiceAge (firstAge+fromIntegral width)
      writeD voice voiceEnvelopeLevel 1
    else frames 0 frequency
{-# NOINLINE renderVoice #-}

-- A sustained chord can keep all three phases and both filter memories in
-- loop arguments. There is no approximation, cached waveform or different
-- transfer function. The general attack/release path uses the same oscillator
-- and filter steps, and pitch edits leave this path at the next adoption.
sustain :: Runtime -> Ptr Word8 -> Ptr Word8 -> Int -> Int32
        -> Double -> Double -> Double -> Double -> IO ()
sustain !runtime !state !voice !width !instrument !frequency !tone !velocity !damping = do
  first <- readD voice voicePhase
  second <- readD voice voiceSecondPhase
  third <- readD voice voiceThirdPhase
  lowL <- readD voice voiceFilterLowL; lowR <- readD voice voiceFilterLowR
  bandL <- readD voice voiceFilterBandL; bandR <- readD voice voiceFilterBandR
  let !dt = min 0.45 (frequency/fromIntegral sampleRate)
      !step2 = secondStep instrument dt
      !step3 = thirdStep instrument dt
      walk !index !p !q !r !l1 !l2 !r1 !r2
        | index >= width = do
            writeD voice voicePhase p; writeD voice voiceSecondPhase q; writeD voice voiceThirdPhase r
            writeD voice voiceFilterLowL l1; writeD voice voiceFilterBandL l2
            writeD voice voiceFilterLowR r1; writeD voice voiceFilterBandR r2
        | otherwise = do
            Stereo x y <- continuousWave runtime instrument tone dt p q r
            let scratch = sampleScratch state index
            g <- readD scratch scratchFilterG
            let FilterStep nextL1 nextL2 outL = filterStep l1 l2 g damping (x*velocity)
                FilterStep nextR1 nextR2 outR = filterStep r1 r2 g damping (y*velocity)
            left <- readD scratch scratchL; right <- readD scratch scratchR
            writeD scratch scratchL (left+outL); writeD scratch scratchR (right+outR)
            walk (index+1) (advancePhase p dt) (advancePhase q step2) (advancePhase r step3)
              nextL1 nextL2 nextR1 nextR2
  walk 0 first second third lowL bandL lowR bandR
{-# NOINLINE sustain #-}

continuous :: Int32 -> Bool
continuous kind = kind == 0 || kind == 1 || kind == 3
{-# INLINE continuous #-}

secondStep, thirdStep :: Int32 -> Double -> Double
secondStep kind dt | kind == 0 = dt*0.5
                   | kind == 1 = dt*1.003
                   | otherwise = dt*1.001
thirdStep kind dt = if kind == 1 then dt*0.997 else dt
{-# INLINE secondStep #-}
{-# INLINE thirdStep #-}

continuousWave :: Runtime -> Int32 -> Double -> Double -> Double -> Double -> Double -> IO Stereo
continuousWave runtime kind tone dt phase phase2 phase3 = do
  let saw = 2*phase-1-polyBlep phase dt
  case kind of
    0 -> do
      fundamental <- sineAt runtime phase
      sub <- sineAt runtime phase2
      let x = 0.22*((0.3+0.4*tone)*saw + 0.55*fundamental+0.45*sub)
      pure (Stereo x x)
    1 -> do
      let secondSaw = 2*phase2-1-polyBlep phase2 (dt*1.003)
          thirdSaw = 2*phase3-1-polyBlep phase3 (dt*0.997)
      fundamental <- sineAt runtime phase
      pure (Stereo (0.13*(0.55*saw+0.7*secondSaw+0.25*fundamental))
                   (0.13*(0.55*saw+0.7*thirdSaw+0.25*fundamental)))
    _ -> do
      let square = (if phase < 0.5 then 1 else -1) + polyBlep phase dt - polyBlep (advancePhase phase 0.5) dt
          bright = (0.75*saw+0.25*square)*(0.7+tone)
          x = 0.30*bright/(1+abs bright)
      pure (Stereo x x)
{-# INLINE continuousWave #-}

wobbleOrdinal, synthOrdinal, pianoOrdinal, fractureOrdinal :: Int32
wobbleOrdinal = fromIntegral (fromEnum Wobble)
synthOrdinal = fromIntegral (fromEnum Synth)
pianoOrdinal = fromIntegral (fromEnum Piano)
fractureOrdinal = fromIntegral (fromEnum Fracture)

renderWobble :: Runtime -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8
             -> Frame -> Double -> Double -> IO (Double,Double)
renderWobble runtime plan track state voice age frequency targetTone = do
  phase <- readD voice voicePhase
  previousMotion <- readD voice voiceWobblePhase
  previousTone <- readD voice voiceWobbleTone
  previousResonance <- readD voice voiceWobbleResonance
  targetResonance <- readD track flatResonance
  motionStep <- readD state stateWobbleStep
  !motion <- if previousMotion < 0 then do
      fallback <- readD track flatWobbleStep
      onsetFrame <- readF voice voiceOnsetFrame
      wrapPhase <$> automationIntegral plan track onsetFrame (onsetFrame+age) fallback
    else pure previousMotion
  let initial = previousMotion < 0
      follow previous target = if initial then target else previous+0.006*(target-previous)
      !tone = follow previousTone targetTone
      !resonance = follow previousResonance targetResonance
      onset = max 0 (1-fromIntegral age/(0.045*fromIntegral sampleRate))
  writeD voice voicePhase (advancePhase phase (frequency/fromIntegral sampleRate))
  writeD voice voiceWobblePhase (advancePhase motion motionStep)
  writeD voice voiceWobbleTone tone
  writeD voice voiceWobbleResonance resonance
  wobbleSource (sineSample (sineTable runtime)) frequency phase motion tone resonance (onset*onset)
{-# INLINE renderWobble #-}

data FilterStep = FilterStep !Double !Double !Double

filterStep :: Double -> Double -> Double -> Double -> Double -> FilterStep
filterStep previousLow previousBand g damping input =
  let band = (previousBand + g*(input-previousLow)) / (1+g*(g+damping))
      low = previousLow + g*band
  in FilterStep (2*low-previousLow) (2*band-previousBand) low
{-# INLINE filterStep #-}

filterSample :: Ptr Word8 -> Int -> Int -> Double -> Double -> Double -> IO Double
filterSample voice lowOffset bandOffset g damping input = do
  previousLow <- readD voice lowOffset; previousBand <- readD voice bandOffset
  let FilterStep nextLow nextBand low = filterStep previousLow previousBand g damping input
  writeD voice bandOffset nextBand
  writeD voice lowOffset nextLow
  pure low
{-# INLINE filterSample #-}

instrumentSample :: Runtime -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Int32
                 -> Frame -> Frame -> Double -> Double -> IO (Double,Double)
instrumentSample runtime plan track state voice instrument age releaseAge frequency tone = do
  phase <- readD voice voicePhase; phase2 <- readD voice voiceSecondPhase; phase3 <- readD voice voiceThirdPhase
  let seconds = fromIntegral age/fromIntegral sampleRate
      !dt = min 0.45 (frequency/fromIntegral sampleRate)
      saw = 2*phase-1-polyBlep phase dt
      decay rate = exp (negate (seconds*rate))
      advance first second third = do
        writeD voice voicePhase (advancePhase phase first)
        writeD voice voiceSecondPhase (advancePhase phase2 second)
        writeD voice voiceThirdPhase (advancePhase phase3 third)
      mono value = pure (value,value)
  case instrument of
    kind | continuous kind -> do
      Stereo left right <- continuousWave runtime kind tone dt phase phase2 phase3
      advance dt (secondStep kind dt) (thirdStep kind dt)
      pure (left,right)
    2 -> do
      modulator <- sineAt runtime phase2
      carrier <- sineAt runtime (wrapPhase (phase+(0.08+tone*0.45)*decay 2.8*modulator))
      fundamental <- sineAt runtime phase
      advance dt (min 0.49 (dt*2.756)) dt
      mono (0.32*decay (1.2+tone*2)*(0.8*carrier+0.2*fundamental))
    4 -> do
      fundamental <- sineAt runtime phase
      let triangle = 1-4*abs (phase-0.5)
      advance dt dt dt
      mono (0.36*decay (2.2+tone*3.0)*(0.45*triangle+0.35*fundamental+0.2*saw))
    5 -> do
      body <- sineAt runtime phase
      noise <- nextNoise voice
      let pitchRatio = frequency/261.6255653005986
          kickHz = pitchRatio*(45+110*decay 45)
      advance (min 0.45 (kickHz/fromIntegral sampleRate)) dt dt
      mono (0.68*(body*decay 8.5+0.2*noise*decay 180))
    6 -> do
      noise <- nextNoise voice
      body <- sineAt runtime phase
      overtone <- sineAt runtime phase2
      advance (180/fromIntegral sampleRate) (331/fromIntegral sampleRate) dt
      mono (0.43*((0.65+tone*0.25)*noise*decay 18+0.3*body*decay 27+0.12*overtone*decay 35))
    7 -> do
      noise <- nextNoise voice
      let metal1 = if phase < 0.5 then 1 else -1
          metal2 = if phase2 < 0.5 then 1 else -1
          metal3 = if phase3 < 0.5 then 1 else -1
          signal = noise*0.65 + (metal1+metal2+metal3)*0.11
      advance (5731/fromIntegral sampleRate) (8123/fromIntegral sampleRate) (10391/fromIntegral sampleRate)
      mono (0.24*signal*decay (35+tone*55)*(1-decay 1700))
    kind | expressiveInstrument kind -> do
      noise <- nextNoise voice
      expressiveSample (sineTable runtime) state voice kind age releaseAge frequency tone noise
    kind | kind == pianoOrdinal -> do
      noise <- nextNoise voice
      pianoSample (sineTable runtime) state voice age releaseAge frequency tone noise
    _ -> samplePCMFrame plan track voice frequency
{-# INLINE instrumentSample #-}

samplePCMFrame :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Double -> IO (Double,Double)
samplePCMFrame plan track voice frequency = do
  sampleIndex <- readI track flatSampleIndex
  if sampleIndex < 0 then pure (0,0) else do
    offset <- readF plan flatSamplesOffset
    let sample = plan `plusPtr` (fromIntegral offset+fromIntegral sampleIndex*sampleStride)
    sourceRate <- readI sample flatSampleRate; channels <- readI sample flatSampleChannels
    sourceFrames <- readF sample flatSampleFrames; dataOffset <- readF sample flatSampleData
    previousPosition <- readD voice voiceSamplePosition
    initialized <- readI voice voiceSampleInitialized
    age <- readF voice voiceAge
    let positionScale = fromIntegral sourceRate/fromIntegral sampleRate*frequency/261.6255653005986
        base = castPtr (plan `plusPtr` fromIntegral dataOffset) :: Ptr Float
        sourcePosition = if initialized == 0 then fromIntegral age*positionScale else previousPosition
        index = floor sourcePosition :: Int
        fraction = sourcePosition-fromIntegral index
    writeD voice voiceSamplePosition (sourcePosition+positionScale)
    writeI voice voiceSampleInitialized 1
    if index >= fromIntegral sourceFrames || index < 0 then pure (0,0) else do
      let next = min (fromIntegral sourceFrames-1) (index+1)
          channel channelIndex = do
            first <- peekElemOff base (index*fromIntegral channels+channelIndex)
            second <- peekElemOff base (next*fromIntegral channels+channelIndex)
            pure (realToFrac first+(realToFrac second-realToFrac first)*fraction)
      left <- channel 0
      right <- if channels == 1 then pure left else channel 1
      pure (left,right)
{-# INLINE samplePCMFrame #-}

sineAt :: Runtime -> Double -> IO Double
sineAt Runtime{sineTable} = sineUnit sineTable
{-# INLINE sineAt #-}

nextNoise :: Ptr Word8 -> IO Double
nextNoise voice = do
  previous <- readId voice voiceNoiseSeed
  let first = previous `xor` (previous `shiftL` 13)
      second = first `xor` (first `shiftR` 7)
      next = second `xor` (second `shiftL` 17)
  writeId voice voiceNoiseSeed next
  pure (fromIntegral (next `shiftR` 11)*(1/9007199254740992)*2-1)
{-# INLINE nextNoise #-}

finiteClip :: Double -> Double
finiteClip value | isNaN value || isInfinite value = 0
                 | otherwise = max (-1) (min 1 value)
{-# INLINE finiteClip #-}

-- Write the dry input and previously accumulated wet return before advancing
-- the ring. Sleeping through unwritten prefix zeroes is a rotation of a fresh
-- ring. After any nonzero write we require a full ring of zeros before sleep:
-- a later delay-time edit may still expose an older echo.
data Stereo = Stereo !Double !Double

delaySample :: Runtime -> Ptr Word8 -> Ptr Word8 -> Int -> Double -> Double -> IO Stereo
delaySample runtime track state slot left right = do
  age <- readI state stateDelayAge
  delayTarget <- readI state stateDelayTarget
  currentDelay <- readD state stateDelayFrames
  let nextDelay = currentDelay + max (-1) (min 1 (fromIntegral delayTarget-currentDelay))
      delayFrames = max 1 (min delayCapacity (round nextDelay))
  writeD state stateDelayFrames nextDelay
  send <- readD track flatDelaySend
  if age == 0 && (send == 0 || (left == 0 && right == 0)) then pure (Stereo 0 0) else do
    writeIndex <- readI state stateDelayWrite
    let readIndex = (fromIntegral writeIndex-delayFrames+delayCapacity) `rem` delayCapacity
        base = delays runtime `plusPtr` (slot*delayCapacity*2*4) :: Ptr Float
    delayedLeft <- if fromIntegral age < delayFrames then pure 0 else realToFrac <$> peekElemOff base (readIndex*2)
    delayedRight <- if fromIntegral age < delayFrames then pure 0 else realToFrac <$> peekElemOff base (readIndex*2+1)
    feedback <- readD track flatDelayFeedback
    let delayLeft = realToFrac (max (-8) (min 8 (left*send+delayedRight*feedback)))
        delayRight = realToFrac (max (-8) (min 8 (right*send+delayedLeft*feedback)))
    pokeElemOff base (fromIntegral writeIndex*2) delayLeft
    pokeElemOff base (fromIntegral writeIndex*2+1) delayRight
    previousZeros <- readI state stateSilentWrites
    let zeros = if delayLeft == 0 && delayRight == 0 then previousZeros+1 else 0
    writeI state stateSilentWrites (if zeros >= fromIntegral delayCapacity then 0 else zeros)
    writeI state stateDelayWrite (if writeIndex+1 >= fromIntegral delayCapacity then 0 else writeIndex+1)
    writeI state stateDelayAge (if zeros >= fromIntegral delayCapacity then 0 else min (fromIntegral delayCapacity) (age+1))
    muted <- readI track flatMuted
    let !wetGain = if muted /= 0 then 0 else 1
    pure (Stereo (delayedLeft*wetGain) (delayedRight*wetGain))
{-# INLINE delaySample #-}

mixTracks :: Runtime -> Ptr Word8 -> Taps -> Bool -> Double -> Int -> Int -> Int -> IO Stereo
mixTracks runtime@Runtime{mixer,mixingSlots} plan taps routed fade count sampleIndex dest = walk 0 0 0
  where
    walk !cursor !accumulatedLeft !accumulatedRight
      | cursor >= count =
          if routed then do
            (!left,!right) <- Mix.finishMix mixer (mixPlanAt plan)
            captureMixer runtime taps fade dest
            pure (Stereo left right)
          else pure (Stereo accumulatedLeft accumulatedRight)
      | otherwise = do
          slot <- fromIntegral <$> peekElemOff mixingSlots cursor
          let state = trackState runtime slot
              scratch = sampleScratch state sampleIndex
          index <- fromIntegral <$> readI state statePlanIndex
          let track = trackAt plan index
          currentGain <- readD state stateGain; targetGain <- readD state stateTargetGain
          currentPan <- readD state statePan; targetPan <- readD state stateTargetPan
          sourceLeft <- readD scratch scratchL; sourceRight <- readD scratch scratchR
          let gain = currentGain+0.004*(targetGain-currentGain)
              pan = currentPan+0.004*(targetPan-currentPan)
              left = sourceLeft*gain*sqrt ((1-pan)*0.5)
              right = sourceRight*gain*sqrt ((1+pan)*0.5)
          writeD state stateGain gain; writeD state statePan pan
          Stereo wetLeft wetRight <- delaySample runtime track state slot left right
          if routed then do
            Mix.writeMixTrack mixer index (left+wetLeft) (right+wetRight)
            walk (cursor+1) accumulatedLeft accumulatedRight
          else do
            recordStrip runtime taps (trackTap index) dest ((left+wetLeft)*fade) ((right+wetRight)*fade)
            -- Retain the original dry-then-wet order of Double additions.
            walk (cursor+1) (accumulatedLeft+left+wetLeft) (accumulatedRight+right+wetRight)
{-# INLINE mixTracks #-}

captureMixer :: Runtime -> Taps -> Double -> Int -> IO ()
captureMixer runtime@Runtime{transport,mixer} taps fade dest = do
  tracksN <- readI transport transportTrackCount
  busesN <- readI transport transportBusCount
  let channels !index
        | index >= fromIntegral tracksN = pure ()
        | otherwise = do
            (left,right) <- Mix.readMixTrack mixer index
            recordStrip runtime taps (trackTap index) dest (left*fade) (right*fade)
            channels (index+1)
      buses !index
        | index >= fromIntegral busesN = pure ()
        | otherwise = do
            (left,right) <- Mix.readMixBus mixer index
            recordStrip runtime taps (busTap index) dest (left*fade) (right*fade)
            buses (index+1)
  channels 0
  buses 0
{-# INLINE captureMixer #-}
