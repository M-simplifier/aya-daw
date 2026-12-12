{-# LANGUAGE BangPatterns #-}
-- | Stage preparation is controller work. The audio thread only follows
-- bounded, already-resolved indices and uses its own state and delay memory.
module Aya.Audio.Mix.DSP
  ( stageBytes, stateBytes, ringBytes, writeStage, stageId, stageSpatial, checkStage
  , processStage, stereoAt, writeStereo, readStereo
  , DelayLine(..), delayLines
  ) where

import Aya.Audio.Mix.Graph
import Data.Bits ((.&.))
import Data.Word (Word8, Word64)
import Foreign (Ptr, plusPtr, peekByteOff, pokeByteOff, peekElemOff, pokeElemOff)

-- Each stage has a tag, stable identity and optional detector index. The rest
-- of the record is a tagged union. All positions below are byte offsets.
stageBytes, stateBytes, ringBytes, tagAt, identityAt, detectorAt, coefficientsAt :: Int
stageBytes = 192
stateBytes = 128
ringBytes = 2 * 131072 * 4
tagAt = 0
identityAt = 8
detectorAt = 16
coefficientsAt = 24

filterTag, compressorTag, dynamicTag, reverbTag, delayTag, saturationTag, limiterTag :: Int
filterTag = 1
compressorTag = 2
dynamicTag = 3
reverbTag = 4
delayTag = 5
saturationTag = 6
limiterTag = 7

writeD :: Ptr Word8 -> Int -> Double -> IO ()
writeD = pokeByteOff
{-# INLINE writeD #-}

readD :: Ptr Word8 -> Int -> IO Double
readD = peekByteOff
{-# INLINE readD #-}

writeI :: Ptr Word8 -> Int -> Int -> IO ()
writeI = pokeByteOff
{-# INLINE writeI #-}

readI :: Ptr Word8 -> Int -> IO Int
readI = peekByteOff
{-# INLINE readI #-}

stereoAt :: Ptr Double -> Int -> Ptr Double
stereoAt slots i = slots `plusPtr` (16 * i)
{-# INLINE stereoAt #-}

writeStereo :: Ptr Double -> Double -> Double -> IO ()
writeStereo addr l r = pokeElemOff addr 0 l >> pokeElemOff addr 1 r
{-# INLINE writeStereo #-}

readStereo :: Ptr Double -> IO (Double,Double)
readStereo addr = (,) <$> peekElemOff addr 0 <*> peekElemOff addr 1
{-# INLINE readStereo #-}

stageId :: Ptr Word8 -> IO Word64
stageId stage = peekByteOff stage identityAt

stageSpatial :: Ptr Word8 -> IO Bool
stageSpatial stage = do
  tag <- readI stage tagAt
  pure (tag == reverbTag || tag == delayTag)

-- Only a detector index can cause a read outside the stage. Spatial reads
-- always use masked indices into a fixed-size ring owned by the runtime.
checkStage :: Ptr Word8 -> (Int -> Bool) -> IO Bool
checkStage stage available = do
  tag <- readI stage tagAt
  key <- readI stage detectorAt
  ident <- stageId stage
  pure (tag >= filterTag && tag <= limiterTag && ident /= 0 &&
        (key == -1 || ((tag == compressorTag || tag == dynamicTag) && available key)))

sampleHz :: Double
sampleHz = 48000

amplitude :: Double -> Double
amplitude db = exp (db * (log 10 / 20))
{-# INLINE amplitude #-}

timeStep :: Double -> Double
timeStep ms = 1 - exp (-1000 / (ms * sampleHz))

msFrames :: Double -> Int
msFrames ms = round (ms * (sampleHz / 1000))

-- Normalized transposed direct-form II. The pole polynomial is
-- 1 + a1 z^-1 + a2 z^-2; gain/boost are symmetric in dB.
data Biquad = Biquad
  { feed0 :: !Double, feed1 :: !Double, feed2 :: !Double
  , pole1 :: !Double, pole2 :: !Double }

normalized :: Double -> Double -> Double -> Double -> Double -> Double -> Biquad
normalized b0 b1 b2 a0 a1 a2 = Biquad (b0/a0) (b1/a0) (b2/a0) (a1/a0) (a2/a0)

passCoefficients :: Bool -> Double -> Double -> Biquad
passCoefficients high hz q =
  let omega = 2 * pi * hz / sampleHz
      c = cos omega
      alpha = sin omega / (2*q)
      edge = if high then 1+c else 1-c
  in normalized (edge/2) (if high then -edge else edge) (edge/2) (1+alpha) (-2*c) (1-alpha)

peakCoefficients :: Double -> Double -> Double -> Biquad
peakCoefficients hz q db =
  let omega = 2 * pi * hz / sampleHz
      c = -2 * cos omega
      a = amplitude (0.5*db)
      alpha = sin omega / (2*q)
  in normalized (1+alpha*a) c (1-alpha*a) (1+alpha/a) c (1-alpha/a)

shelfCoefficients :: Bool -> Double -> Double -> Biquad
shelfCoefficients high hz db =
  let omega = 2 * pi * hz / sampleHz
      c = cos omega
      a = amplitude (0.5*db)
      plus = a+1
      minus = a-1
      beta = sqrt (2*a) * sin omega
  in if high
     then normalized (a*(plus+minus*c+beta)) (-2*a*(minus+plus*c)) (a*(plus+minus*c-beta))
                     (plus-minus*c+beta) (2*(minus-plus*c)) (plus-minus*c-beta)
     else normalized (a*(plus-minus*c+beta)) (2*a*(minus-plus*c)) (a*(plus-minus*c-beta))
                     (plus+minus*c+beta) (-2*(minus+plus*c)) (plus+minus*c-beta)

writeBiquad :: Ptr Word8 -> Biquad -> IO ()
writeBiquad p bq = do
  writeD p 0 (feed0 bq)
  writeD p 8 (feed1 bq)
  writeD p 16 (feed2 bq)
  writeD p 24 (pole1 bq)
  writeD p 32 (pole2 bq)

-- Sidechain, compressor and dynamic-EQ share one detector.
thresholdAt, attackAt, releaseAt, slopeAt, kneeAt, makeupAt, blendAt,
  depthAt, dipScaleAt, dipBiquadAt :: Int
thresholdAt = 0
attackAt = 8
releaseAt = 16
slopeAt = 24
kneeAt = 32
makeupAt = 40
blendAt = 48
depthAt = 24
dipScaleAt = 32
dipBiquadAt = 40

-- Ring metadata and feedback attenuation are prepared ahead of the callback.
roomPredelayAt, roomPoleAt, roomWetAt, roomInjectAt, lineLengthsAt, lineGainsAt :: Int
roomPredelayAt = 0
roomPoleAt = 8
roomWetAt = 16
roomInjectAt = 24
lineLengthsAt = 32
lineGainsAt = 96

echoLengthAt, echoCrossAt, echoStraightAt, echoPoleAt, echoWetAt :: Int
echoLengthAt = 0
echoCrossAt = 8
echoStraightAt = 16
echoPoleAt = 24
echoWetAt = 32

writeStage :: Ptr Word8 -> Stage -> IO ()
writeStage stage s = do
  pokeByteOff stage identityAt (stageIdentity s)
  writeI stage detectorAt (maybe (-1) id (stageKey s))
  let p = stage `plusPtr` coefficientsAt
      tag = writeI stage tagAt
      filterWith bq = tag filterTag >> writeBiquad p bq
      detect d = do
        writeD p thresholdAt (thresholdDb d)
        writeD p attackAt (timeStep (attackMs d))
        writeD p releaseAt (timeStep (releaseMs d))
  case stageProcessor s of
    Highpass hz q -> filterWith (passCoefficients True hz q)
    Lowpass hz q -> filterWith (passCoefficients False hz q)
    Peak hz q db -> filterWith (peakCoefficients hz q db)
    LowShelf hz db -> filterWith (shelfCoefficients False hz db)
    HighShelf hz db -> filterWith (shelfCoefficients True hz db)
    Compressor d (Compression ratio knee makeup wet) -> do
      tag compressorTag
      detect d
      writeD p slopeAt (1 - recip ratio)
      writeD p kneeAt knee
      writeD p makeupAt (amplitude makeup)
      writeD p blendAt wet
    DynamicEq d dip -> do
      tag dynamicTag
      detect d
      let depth = dipDepthDb dip
      writeD p depthAt depth
      writeD p dipScaleAt (1 / max 1e-12 (1 - amplitude (-depth)))
      writeBiquad (p `plusPtr` dipBiquadAt) (peakCoefficients (dipHz dip) (dipQ dip) (-depth))
    Reverb room -> tag reverbTag >> prepareRoom p room
    Delay echo -> do
      tag delayTag
      writeI p echoLengthAt (msFrames (echoMs echo))
      writeD p echoCrossAt (echoFeedback echo * echoPingPong echo)
      writeD p echoStraightAt (echoFeedback echo * (1-echoPingPong echo))
      writeD p echoPoleAt (0.9 * echoDamping echo)
      writeD p echoWetAt (echoMix echo)
    Saturator drive wet -> tag saturationTag >> writeD p 0 (amplitude drive) >> writeD p 8 wet
    Limiter limit release -> tag limiterTag >> writeD p 0 (amplitude limit) >> writeD p 8 (timeStep release)

-- Offline snapshots need only the readable suffix of each line of a
-- fixed effect. Offsets and lengths are in Float cells relative to its
-- own ring. Retain the complete six small allpass lines.
data DelayLine = DelayLine
  { lineStart :: !Int
  , lineCapacity :: !Int
  , lineHistory :: !Int
  }

delayLines :: Processor -> [DelayLine]
delayLines (Delay echo) =
  [DelayLine start 131072 (msFrames (echoMs echo)) | start <- [0,131072]]
delayLines (Reverb room) =
  [DelayLine (8192*i) 8192 n | (i,n) <- zip [0..] (roomLengths room)] ++
  [DelayLine start 16384 (msFrames (roomPreDelayMs room)) | start <- [65536,81920]] ++
  [DelayLine (98304+1024*i) 1024 1024 | i <- [0..5]]
delayLines _ = []

roomLengths :: Room -> [Int]
roomLengths room = [2 * round (base * roomSize room / 2) + 1
                   | base <- [606,852,1012,1212,1450,1662,1876,2080]]

prepareRoom :: Ptr Word8 -> Room -> IO ()
prepareRoom p room = do
  -- Nearest odd, distinct lengths in samples. Each row incurs the same
  -- low-frequency loss per second, even when the room size changes.
  let lengths = roomLengths room
      gains = [exp (log 0.001 * fromIntegral n / (sampleHz * roomDecay room)) | n <- lengths]
      injection = sqrt (1 - sum (map (\g -> g*g) gains) / 8)
  writeI p roomPredelayAt (msFrames (roomPreDelayMs room))
  writeD p roomPoleAt (roomDamping room * 0.9)
  writeD p roomWetAt (roomMix room)
  writeD p roomInjectAt injection
  mapM_ (\(i,n) -> writeI p (lineLengthsAt+8*i) n) (zip [0..] lengths)
  mapM_ (\(i,g) -> writeD p (lineGainsAt+8*i) g) (zip [0..] gains)

-- This guard is far outside the musical range. It stops malicious gain
-- cascades contaminating the next state and flushes inaudible subnormals.
clean :: Double -> Double
clean x
  | x > 1e6 = 1e6
  | x < -1e6 = -1e6
  | abs x >= 1e-25 = x
  | otherwise = 0
{-# INLINE clean #-}

wetMix :: Double -> Double -> Double -> Double
wetMix wet dry treated = clean (dry + wet * (treated-dry))
{-# INLINE wetMix #-}

biquad :: Ptr Word8 -> Ptr Word8 -> Double -> IO Double
biquad p state input = do
  b0 <- readD p 0
  b1 <- readD p 8
  b2 <- readD p 16
  a1 <- readD p 24
  a2 <- readD p 32
  z1 <- readD state 0
  z2 <- readD state 8
  let out = clean (input*b0 + z1)
  writeD state 0 (clean (input*b1 + z2 - out*a1))
  writeD state 8 (clean (input*b2 - out*a2))
  pure out
{-# INLINE biquad #-}

softKnee :: Double -> Double -> Double
softKnee over knee
  | over <= -half = 0
  | over >= half = over
  | otherwise = (over+half)*(over+half) / (2*knee)
  where half = knee/2
{-# INLINE softKnee #-}

-- Log-domain gain smoothing. A keyed band dip reaches the specified depth
-- 12 dB above threshold, interpolating between unity and a fixed bell.
dynamics :: Bool -> Ptr Word8 -> Ptr Word8 -> Ptr Double -> Ptr Double -> IO ()
dynamics !isDip !p !state !key !signal = do
  (kl,kr) <- readStereo key
  (l,r) <- readStereo signal
  threshold <- readD p thresholdAt
  previous <- readD state 0
  let peak = max (abs kl) (abs kr)
      over = (20 / log 10) * log (max 1e-12 peak) - threshold
  desired <- if isDip
    then do
      depth <- readD p depthAt
      pure (depth * min 1 (max 0 (over / 12)))
    else do
      slope <- readD p slopeAt
      knee <- readD p kneeAt
      pure (slope * softKnee over knee)
  step <- readD p (if desired > previous then attackAt else releaseAt)
  let reduction = clean (previous + step*(desired-previous))
      gain = amplitude (-reduction)
  writeD state 0 reduction
  if isDip
    then do
      let filterPlan = p `plusPtr` dipBiquadAt
      bl <- biquad filterPlan (state `plusPtr` 8) l
      br <- biquad filterPlan (state `plusPtr` 24) r
      scale <- readD p dipScaleAt
      let weight = min 1 ((1-gain)*scale)
      writeStereo signal (wetMix weight l bl) (wetMix weight r br)
    else do
      makeup <- readD p makeupAt
      wet <- readD p blendAt
      let factor = 1 + wet * (makeup*gain-1)
      writeStereo signal (clean (l*factor)) (clean (r*factor))
{-# NOINLINE dynamics #-}

limitStereo :: Ptr Word8 -> Ptr Word8 -> Ptr Double -> IO ()
limitStereo p state signal = do
  (l,r) <- readStereo signal
  level <- readD p 0
  release <- readD p 8
  oldReduction <- readD state 0
  let peak = max (abs l) (abs r)
      gain = min (level / max level peak) (1 - oldReduction * (1-release))
  writeD state 0 (clean (1-gain))
  writeStereo signal (clean (l*gain)) (clean (r*gain))
{-# INLINE limitStereo #-}

-- First-order antiderivative of x/sqrt(1+x^2), rationalized. The same
-- expression handles identical adjacent samples without an epsilon branch.
saturate :: Ptr Word8 -> Int -> Double -> Double -> Double -> IO Double
saturate state offset drive wet input = do
  previous <- readD state offset
  let x = input * drive
      shaped = (x+previous) / (sqrt (1+x*x) + sqrt (1+previous*previous))
  writeD state offset x
  pure (wetMix wet input shaped)
{-# INLINE saturate #-}

-- Each time processor owns a ring slot. Age is reset on seek/retirement,
-- so no stale sample can leak even when a large ring is cheaply reused.
ringRead :: Ptr Float -> Int -> Int -> Int -> Int -> IO Double
ringRead ring start mask age delay
  | age < delay = pure 0
  | otherwise = realToFrac <$> peekElemOff ring (start + ((age-delay) .&. mask))
{-# INLINE ringRead #-}

ringWrite :: Ptr Float -> Int -> Int -> Int -> Double -> IO ()
ringWrite ring start mask age value = pokeElemOff ring (start + (age .&. mask)) (realToFrac (clean value))
{-# INLINE ringWrite #-}

lowpass :: Ptr Word8 -> Int -> Double -> Double -> IO Double
lowpass state offset pole x = do
  prior <- readD state offset
  let y = clean (x + pole * (prior-x))
  writeD state offset y
  pure y
{-# INLINE lowpass #-}

echoStereo :: Ptr Word8 -> Ptr Word8 -> Ptr Float -> Ptr Double -> IO ()
echoStereo !p !state !ring !signal = do
  (l,r) <- readStereo signal
  age <- readI state 0
  len <- readI p echoLengthAt
  cross <- readD p echoCrossAt
  straight <- readD p echoStraightAt
  pole <- readD p echoPoleAt
  wet <- readD p echoWetAt
  dl <- ringRead ring 0 131071 age len >>= lowpass state 8 pole
  dr <- ringRead ring 131072 131071 age len >>= lowpass state 16 pole
  ringWrite ring 0 131071 age (l + dl*straight + dr*cross)
  ringWrite ring 131072 131071 age (r + dr*straight + dl*cross)
  writeI state 0 (age+1)
  writeStereo signal (wetMix wet l dl) (wetMix wet r dr)
{-# NOINLINE echoStereo #-}

-- Eight 8192-sample lines, two 16384-sample predelays and six short
-- allpasses occupy disjoint regions of the same ring budget as an echo.
allpass :: Ptr Float -> Int -> Int -> Int -> Double -> IO Double
allpass ring age channel lag x = do
  let start = 98304 + channel * 1024
      g = 0.625
  delayed <- ringRead ring start 1023 age lag
  let v = x - g*delayed
  ringWrite ring start 1023 age v
  pure (delayed + g*v)
{-# INLINE allpass #-}

lineRead :: Ptr Word8 -> Ptr Word8 -> Ptr Float -> Int -> Double -> Int -> IO Double
lineRead p state ring age pole i = do
  len <- readI p (lineLengthsAt + 8*i)
  delayed <- ringRead ring (8192*i) 8191 age len
  lowpass state (8+8*i) pole delayed
{-# INLINE lineRead #-}

lineWrite :: Ptr Word8 -> Ptr Float -> Int -> Int -> Double -> Double -> IO ()
lineWrite p ring age i inject scatter = do
  feedback <- readD p (lineGainsAt + 8*i)
  ringWrite ring (8192*i) 8191 age (inject + feedback * scatter * 0.3535533905932738)
{-# INLINE lineWrite #-}

roomStereo :: Ptr Word8 -> Ptr Word8 -> Ptr Float -> Ptr Double -> IO ()
roomStereo !p !state !ring !signal = do
  (l,r) <- readStereo signal
  age <- readI state 0
  len <- readI p roomPredelayAt
  pole <- readD p roomPoleAt
  wet <- readD p roomWetAt
  inject <- readD p roomInjectAt
  ringWrite ring 65536 16383 age l
  ringWrite ring 81920 16383 age r
  pl <- ringRead ring 65536 16383 age len
  pr <- ringRead ring 81920 16383 age len
  xl <- allpass ring age 0 113 pl >>= allpass ring age 1 157 >>= allpass ring age 2 239
  xr <- allpass ring age 3 127 pr >>= allpass ring age 4 181 >>= allpass ring age 5 263
  let readLine = lineRead p state ring age pole
  a <- readLine 0
  b <- readLine 1
  c <- readLine 2
  d <- readLine 3
  e <- readLine 4
  f <- readLine 5
  g <- readLine 6
  h <- readLine 7
  -- Orthogonal Hadamard butterfly. The two pickup vectors have zero dot
  -- product; opposite signs decorrelate the sides even for a mono source.
  let u0 = (a+b)+(c+d)
      u1 = (a-b)+(c-d)
      u2 = (a+b)-(c+d)
      u3 = (a-b)-(c-d)
      v0 = (e+f)+(g+h)
      v1 = (e-f)+(g-h)
      v2 = (e+f)-(g+h)
      v3 = (e-f)-(g-h)
      sendL = xl * inject
      sendR = xr * inject
      scatter = lineWrite p ring age
  scatter 0 sendL (u0+v0)
  scatter 1 sendR (u1+v1)
  scatter 2 (-sendR) (u2+v2)
  scatter 3 sendL (u3+v3)
  scatter 4 sendR (u0-v0)
  scatter 5 (-sendL) (u1-v1)
  scatter 6 sendR (u2-v2)
  scatter 7 sendL (u3-v3)
  let leftPickup = (a+b-c+d-e+f-g-h) * 0.3535533905932738
      rightPickup = (a-b+c+d-e-f+g-h) * 0.3535533905932738
  writeI state 0 (age+1)
  writeStereo signal (wetMix wet l leftPickup) (wetMix wet r rightPickup)
{-# NOINLINE roomStereo #-}

-- Use the current strip's frame cell as the working stereo pair. No list of
-- intermediate audio blocks or boxed frame results crosses a stage boundary.
processStage :: Ptr Word8 -> Ptr Word8 -> Ptr Float -> Ptr Double -> Ptr Double -> IO ()
processStage !stage !state !ring !slots !signal = do
  tag <- readI stage tagAt
  let p = stage `plusPtr` coefficientsAt
  case () of
    _ | tag == filterTag -> do
          (l,r) <- readStereo signal
          outL <- biquad p state l
          outR <- biquad p (state `plusPtr` 16) r
          writeStereo signal outL outR
      | tag == compressorTag || tag == dynamicTag -> do
          key <- readI stage detectorAt
          dynamics (tag == dynamicTag) p state (if key < 0 then signal else stereoAt slots key) signal
      | tag == reverbTag -> roomStereo p state ring signal
      | tag == delayTag -> echoStereo p state ring signal
      | tag == saturationTag -> do
          (l,r) <- readStereo signal
          drive <- readD p 0
          wet <- readD p 8
          outL <- saturate state 0 drive wet l
          outR <- saturate state 8 drive wet r
          writeStereo signal outL outR
      | tag == limiterTag -> limitStereo p state signal
      | otherwise -> writeStereo signal 0 0
{-# NOINLINE processStage #-}
