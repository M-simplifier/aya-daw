{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE NamedFieldPuns #-}
-- | Flat plan producer and single-owner stereo graph evaluator. No pointer
-- into a publication slot is retained across calls to 'installMix'.
module Aya.Audio.Mix.Runtime
  ( MixRuntime, mixPlanBytes, writeMixPlan, checkMixPlan, mixEnabled, mixBusCount
  , withMixRuntime, installMix, resetMix, writeMixTrack, finishMix, readMixTrack, readMixBus
  , mixHistory, mixHistoryBound
  ) where

import Aya.Audio.Checkpoint (Region, region, ringSlices)
import Aya.Audio.Mix.Graph
import Aya.Audio.Mix.DSP
import Control.Exception (bracket)
import Control.Monad (forM, forM_, when)
import Data.Bits (setBit, testBit)
import Data.Word (Word8, Word64)
import Foreign (Ptr, mallocBytes, free, fillBytes, plusPtr, peekByteOff, pokeByteOff, peekElemOff, pokeElemOff)

-- Private 64-bit ABI. The enclosing audio plan owns the schema version.
-- Stages and taps are packed in topological node order.
headerBytes, fingerprintAt, nodeCountAt, busCountAt, stageCountAt, tapCountAt :: Int
headerBytes = 64
fingerprintAt = 0
nodeCountAt = 8
busCountAt = 16
stageCountAt = 24
tapCountAt = 32

nodeBytes, inputAt, outputAt, firstStageAt, stagesAt, firstTapAt, tapsAt,
  leftGainAt, rightGainAt, sideAt, muteAt :: Int
nodeBytes = 80
inputAt = 0
outputAt = 8
firstStageAt = 16
stagesAt = 24
firstTapAt = 32
tapsAt = 40
leftGainAt = 48
rightGainAt = 56
sideAt = 64
muteAt = 72

tapBytes, destinationAt, tapGainAt, preAt :: Int
tapBytes = 24
destinationAt = 0
tapGainAt = 8
preAt = 16

stageBase, tapBase, mixPlanBytes :: Int
stageBase = headerBytes + (masterSlot+1)*nodeBytes
tapBase = stageBase + maxInserts*stageBytes
mixPlanBytes = tapBase + maxSends*tapBytes

nodeAt, stageAt, tapAt :: Ptr Word8 -> Int -> Ptr Word8
nodeAt p i = p `plusPtr` (headerBytes + i*nodeBytes)
stageAt p i = p `plusPtr` (stageBase + i*stageBytes)
tapAt p i = p `plusPtr` (tapBase + i*tapBytes)
{-# INLINE nodeAt #-}
{-# INLINE stageAt #-}
{-# INLINE tapAt #-}

readI :: Ptr Word8 -> Int -> IO Int
readI = peekByteOff
{-# INLINE readI #-}
writeI :: Ptr Word8 -> Int -> Int -> IO ()
writeI = pokeByteOff
{-# INLINE writeI #-}
readD :: Ptr Word8 -> Int -> IO Double
readD = peekByteOff
{-# INLINE readD #-}

fingerprint :: Ptr Word8 -> IO Word64
fingerprint p = peekByteOff p fingerprintAt
{-# INLINE fingerprint #-}

mixEnabled :: Ptr Word8 -> IO Bool
mixEnabled p = (/=0) <$> fingerprint p
{-# INLINE mixEnabled #-}

mixBusCount :: Ptr Word8 -> IO Int
mixBusCount p = readI p busCountAt
{-# INLINE mixBusCount #-}

writeMixPlan :: Ptr Word8 -> MixPlan -> IO ()
writeMixPlan p plan = do
  fillBytes p 0 mixPlanBytes
  let nodes = graphNodes plan
      starts measure = scanl (\acc n -> acc + length (measure n)) 0 nodes
  pokeByteOff p fingerprintAt (graphFingerprint plan)
  writeI p nodeCountAt (length nodes)
  writeI p busCountAt (length (busIds plan))
  writeI p stageCountAt (sum (map (length . nodeRack) nodes))
  writeI p tapCountAt (sum (map (length . nodeSends) nodes))
  forM_ (zip [0..] (zip3 nodes (starts nodeRack) (starts nodeSends))) $ \(i,(n,firstStage,firstTap)) -> do
    let addr = nodeAt p i
        balance = nodePan n
    writeI addr inputAt (nodeSlot n)
    writeI addr outputAt (maybe (-1) id (nodeOutput n))
    writeI addr firstStageAt firstStage
    writeI addr stagesAt (length (nodeRack n))
    writeI addr firstTapAt firstTap
    writeI addr tapsAt (length (nodeSends n))
    pokeByteOff addr leftGainAt (nodeGain n * sqrt (1 - max 0 balance))
    pokeByteOff addr rightGainAt (nodeGain n * sqrt (1 + min 0 balance))
    pokeByteOff addr sideAt ((nodeWidth n - 1) / 2)
    writeI addr muteAt (fromEnum (nodeMuted n))
    forM_ (zip [firstStage..] (nodeRack n)) $ \(j,stage) -> writeStage (stageAt p j) stage
    forM_ (zip [firstTap..] (nodeSends n)) $ \(j,tap) -> do
      let record = tapAt p j
      writeI record destinationAt (tapSlot tap)
      pokeByteOff record tapGainAt (tapGain tap)
      writeI record preAt (fromEnum (tapPre tap))

-- A fresh process validates the bounds and causal ordering of flattened
-- references before adoption. Only already-finished channels can be keys.
checkMixPlan :: Ptr Word8 -> Int -> IO Bool
checkMixPlan p tracks = do
  buses <- mixBusCount p
  count <- readI p nodeCountAt
  stages <- readI p stageCountAt
  taps <- readI p tapCountAt
  let bounded n cap = n >= 0 && n <= cap
      bus slot = slot >= maxMixTracks && slot < maxMixTracks+buses
      source slot = (slot >= 0 && slot < tracks) || bus slot
      checkNodes !i !stageStart !tapStart !spatial !trackBits !busBits
        | i >= count = pure (stageStart == stages && tapStart == taps && spatial <= maxSpatial)
        | otherwise = do
            let n = nodeAt p i
            input <- readI n inputAt
            output <- readI n outputAt
            i0 <- readI n firstStageAt
            size <- readI n stagesAt
            t0 <- readI n firstTapAt
            nr <- readI n tapsAt
            let master = input == masterSlot
                seen slot | slot < maxMixTracks = testBit trackBits slot
                          | otherwise = testBit busBits (slot-maxMixTracks)
                detected slot = source slot && seen slot
                downstream slot = (bus slot || slot == masterSlot) && slot /= input && not (seen slot)
                nodeOK = (master || source input) && not (seen input)
                  && (if master then output == -1 && nr == 0 else downstream output)
                  && i0 == stageStart && bounded size 12 && i0+size <= stages
                  && t0 == tapStart && bounded nr 8 && t0+nr <= taps
                checkStages !k !used
                  | k >= i0+size = checkTaps t0 used
                  | otherwise = do
                      let stage = stageAt p k
                      valid <- checkStage stage detected
                      big <- stageSpatial stage
                      if valid then checkStages (k+1) (used + fromEnum big) else pure False
                checkTaps !k !used
                  | k >= t0+nr =
                      let continue = checkNodes (i+1) (i0+size) (t0+nr) used
                      in if input < maxMixTracks then continue (setBit trackBits input) busBits
                         else continue trackBits (setBit busBits (input-maxMixTracks))
                  | otherwise = do
                      dest <- readI (tapAt p k) destinationAt
                      if bus dest && downstream dest then checkTaps (k+1) used else pure False
            if nodeOK then checkStages i0 spatial else pure False
  if bounded tracks maxMixTracks && bounded buses maxMixBuses && count == tracks+buses+1
     && bounded stages maxInserts && bounded taps maxSends
    then checkNodes 0 0 0 0 (0 :: Word64) (0 :: Word64)
    else pure False

-- Ordinary and spatial stages have separate state pools. Spatial slots have
-- fixed associated ring storage, so a channel move never copies a delay line.
data MixRuntime = MixRuntime
  { lastFingerprint :: !(Ptr Word64)
  , inputs :: !(Ptr Double)
  , signals :: !(Ptr Double)
  , identities :: !(Ptr Word64)
  , bindings :: !(Ptr Int)
  , states :: !(Ptr Word8)
  , rings :: !(Ptr Float)
  }

stateSlots :: Int
stateSlots = maxSpatial + maxInserts

-- The graph, bindings and stage identities are constant for a linear bounce.
-- All inputs are consumed and all signals overwritten in topological order.
-- Only processor state and the rings of live spatial slots cross a frame.
mixHistoryBound :: MixPlan -> Int
mixHistoryBound plan = stateSlots * stateBytes +
  sum [4 * lineHistory line | (_,bank) <- spatialBanks plan, line <- bank]

spatialBanks :: MixPlan -> [(Int,[DelayLine])]
spatialBanks plan =
  [(i,bank) | (i,stage) <- zip [0..] (concatMap nodeRack (graphNodes plan))
            , let bank = delayLines (stageProcessor stage), not (null bank)]

mixHistory :: MixPlan -> MixRuntime -> IO [Region MixRuntime]
mixHistory plan m = do
  banks <- forM (spatialBanks plan) $ \(stage,bank) -> do
    slot <- peekElemOff (bindings m) stage
    age <- readI (states m) (slot * stateBytes)
    pure [region rings (slot * ringBytes + 4 * (lineStart line + start)) (4*n)
         | line <- bank
         , (start,n) <- ringSlices (lineCapacity line) age (min age (lineHistory line))]
  pure (region states 0 (stateSlots * stateBytes) : concat banks)

withMixRuntime :: (MixRuntime -> IO a) -> IO a
withMixRuntime action =
  bracket (mallocBytes size) free $ \base -> do
    fillBytes base 0 size
    action MixRuntime
      { lastFingerprint = base
      , inputs = base `plusPtr` inputBase
      , signals = base `plusPtr` signalBase
      , identities = base `plusPtr` identityBase
      , bindings = base `plusPtr` bindingBase
      , states = base `plusPtr` stateBase
      , rings = base `plusPtr` ringBase }
  where
    inputBase = 8
    signalBase = inputBase + 16*maxMixTracks
    identityBase = signalBase + 16*(masterSlot+1)
    bindingBase = identityBase + 8*stateSlots
    stateBase = bindingBase + 8*maxInserts
    ringBase = stateBase + stateSlots*stateBytes
    size = ringBase + maxSpatial*ringBytes

resetMix :: MixRuntime -> IO ()
resetMix MixRuntime{states,inputs,signals} = do
  fillBytes inputs 0 (16*maxMixTracks)
  fillBytes signals 0 (16*(masterSlot+1))
  fillBytes states 0 (stateSlots*stateBytes)

-- Preserve state for the same compatible processor. Retire everything else
-- first, so a replacement cannot steal a state slot needed later in the walk.
installMix :: MixRuntime -> Ptr Word8 -> IO Bool
installMix MixRuntime{lastFingerprint,identities,bindings,states,inputs,signals} p = do
  old <- peekElemOff lastFingerprint 0
  new <- fingerprint p
  count <- readI p stageCountAt
  let present !ident !j
        | j >= count = pure False
        | otherwise = do
            target <- stageId (stageAt p j)
            if target == ident then pure True else present ident (j+1)
      retire !slot
        | slot >= stateSlots = pure ()
        | otherwise = do
            ident <- peekElemOff identities slot
            when (ident /= 0) $ do
              keep <- present ident 0
              when (not keep) $ do
                pokeElemOff identities slot 0
                fillBytes (states `plusPtr` (stateBytes*slot)) 0 stateBytes
            retire (slot+1)
      findSlot !target !vacant !slot !limit
        | slot >= limit = pure vacant
        | otherwise = do
            ident <- peekElemOff identities slot
            if target == ident then pure slot
              else findSlot target (if ident == 0 then slot else vacant) (slot+1) limit
      assign !j
        | j >= count = pure ()
        | otherwise = do
            let entry = stageAt p j
            ident <- stageId entry
            spatial <- stageSpatial entry
            slot <- if spatial then findSlot ident 0 0 maxSpatial
                               else findSlot ident maxSpatial maxSpatial stateSlots
            pokeElemOff bindings j slot
            pokeElemOff identities slot ident
            assign (j+1)
  retire 0
  assign 0
  fillBytes inputs 0 (16*maxMixTracks)
  fillBytes signals 0 (16*(masterSlot+1))
  pokeElemOff lastFingerprint 0 new
  pure (old /= new)

-- Sources that the instrument kernel skipped this frame feed silence. An
-- effect tail is still evaluated, and stem taps remain valid until next frame.
writeMixTrack :: MixRuntime -> Int -> Double -> Double -> IO ()
writeMixTrack runtime i l r =
  when (i >= 0 && i < maxMixTracks) (writeStereo (stereoAt (inputs runtime) i) l r)
{-# INLINE writeMixTrack #-}

readMixTrack :: MixRuntime -> Int -> IO (Double,Double)
readMixTrack runtime i
  | i >= 0 && i < maxMixTracks = readStereo (stereoAt (signals runtime) i)
  | otherwise = pure (0,0)
{-# INLINE readMixTrack #-}

readMixBus :: MixRuntime -> Int -> IO (Double,Double)
readMixBus runtime i
  | i >= 0 && i < maxMixBuses = readStereo (stereoAt (signals runtime) (maxMixTracks+i))
  | otherwise = pure (0,0)
{-# INLINE readMixBus #-}

accumulate :: Ptr Double -> Int -> Double -> Double -> IO ()
accumulate slots i l r = do
  let dst = stereoAt slots i
  (pl,pr) <- readStereo dst
  writeStereo dst (pl+l) (pr+r)
{-# INLINE accumulate #-}

processGraph :: MixRuntime -> Ptr Word8 -> IO ()
processGraph MixRuntime{inputs,signals,bindings,states,rings} p = do
  buses <- mixBusCount p
  count <- readI p nodeCountAt
  let clearBuses !i
        | i >= buses = writeStereo (stereoAt signals masterSlot) 0 0
        | otherwise = writeStereo (stereoAt signals (maxMixTracks+i)) 0 0 >> clearBuses (i+1)
      process !i
        | i >= count = pure ()
        | otherwise = do
            let n = nodeAt p i
            slot <- readI n inputAt
            muted <- readI n muteAt
            let signal = stereoAt signals slot
            when (slot < maxMixTracks) $ do
              let src = stereoAt inputs slot
              (l,r) <- readStereo src
              writeStereo src 0 0
              writeStereo signal l r
            when (muted /= 0) (writeStereo signal 0 0)
            first <- readI n firstStageAt
            size <- readI n stagesAt
            let runRack !j
                  | j >= first+size = pure ()
                  | otherwise = do
                      state <- peekElemOff bindings j
                      let local = states `plusPtr` (state*stateBytes)
                          ring = rings `plusPtr` (if state < maxSpatial then state*ringBytes else 0)
                      processStage (stageAt p j) local ring signals signal
                      runRack (j+1)
            runRack first
            if muted /= 0 then writeStereo signal 0 0
              else when (slot /= masterSlot) $ do
                (preL,preR) <- readStereo signal
                lg <- readD n leftGainAt
                rg <- readD n rightGainAt
                width <- readD n sideAt
                let side = (preL - preR) * width
                    postL = (preL+side) * lg
                    postR = (preR-side) * rg
                writeStereo signal postL postR
                output <- readI n outputAt
                accumulate signals output postL postR
                start <- readI n firstTapAt
                nr <- readI n tapsAt
                let send !j
                      | j >= start+nr = pure ()
                      | otherwise = do
                          let tap = tapAt p j
                          dest <- readI tap destinationAt
                          pre <- readI tap preAt
                          gain <- readD tap tapGainAt
                          if pre == 0 then accumulate signals dest (postL*gain) (postR*gain)
                            else accumulate signals dest (preL*gain) (preR*gain)
                          send (j+1)
                send start
            process (i+1)
  clearBuses 0
  process 0
{-# NOINLINE processGraph #-}

finishMix :: MixRuntime -> Ptr Word8 -> IO (Double,Double)
finishMix runtime p = do
  processGraph runtime p
  readStereo (stereoAt (signals runtime) masterSlot)
{-# INLINE finishMix #-}
