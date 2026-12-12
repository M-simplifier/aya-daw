{-# LANGUAGE BangPatterns #-}
module Aya.Audio.Synth (mixSynth, updateSynthControls) where

import Aya.Audio.Layout
import Aya.Audio.Oscillator (sineSample, wrapPhase, polyBlep)
import Aya.Audio.Plan (automationIntegral, automationValue)
import Aya.Audio.Types (Frame, Parameter(..), Waveform(..), sampleRate)
import Data.Bits ((.&.))
import Data.Int (Int32)
import Data.Word (Word8)
import Foreign (Ptr, peekByteOff, pokeByteOff)

-- Each voice owns the phases, smoothed controls, filter integrators and the
-- decimator history. The flat track is immutable until the next plan adoption.
synthPhaseA, synthPhaseB, synthPhaseMod, synthPhaseSub, synthMotion,
  synthPm, synthFold, synthDrive, synthVowel, synthHistoryIndex, synthDC,
  synthFirstFormant, synthSecondFormant, synthLowPass, synthInitialized, synthHistory :: Int
synthPhaseA = 0
synthPhaseB = 8
synthPhaseMod = 16
synthPhaseSub = 24
synthMotion = 32
synthPm = 40
synthFold = 48
synthDrive = 56
synthVowel = 64
synthHistoryIndex = 72
synthDC = 80
synthFirstFormant = 88
synthSecondFormant = 104
synthLowPass = 120
synthInitialized = 136
synthHistory = 144

readD :: Ptr Word8 -> Int -> IO Double
readD = peekByteOff
{-# INLINE readD #-}

writeD :: Ptr Word8 -> Int -> Double -> IO ()
writeD = pokeByteOff
{-# INLINE writeD #-}

updateSynthControls :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Frame -> IO ()
updateSynthControls plan track state frame = do
  target PmIndex flatSynthPmIndex stateSynthPmIndex
  target Fold flatSynthFold stateSynthFold
  target Drive flatSynthDrive stateSynthDrive
  target Vowel flatSynthVowel stateSynthVowel
  where
    target parameter source destination = do
      fallback <- readD track source
      automationValue plan track parameter frame fallback >>= writeD state destination
    {-# INLINE target #-}
{-# INLINE updateSynthControls #-}

mixSynth :: Ptr Double -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8
         -> Frame -> Double -> Double -> Double -> IO ()
mixSynth !table !plan !track !state !scratch !memory !age !frequency !envelope !velocity = do
  !sample <- renderSynth table plan track state scratch memory age frequency
  let value = sample*envelope*velocity
  left <- readD scratch scratchL
  right <- readD scratch scratchR
  writeD scratch scratchL (left+value)
  writeD scratch scratchR (right+value)
{-# NOINLINE mixSynth #-}

renderSynth :: Ptr Double
            -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8
            -> Frame -> Double -> IO Double
renderSynth !table !plan !track !state !scratch !memory !age !frequency = do
  let noteStep = frequency / fromIntegral sampleRate
      sine = sineSample table
  started <- peekByteOff memory synthInitialized :: IO Int32
  let initial = started == 0
      advance offset step = do
        !phase <- if initial then pure (wrapPhase (fromIntegral age*step)) else readD memory offset
        writeD memory offset (wrapPhase (phase+step))
        pure phase
      control offset targetOffset = do
        target <- readD state targetOffset
        !value <- if initial then pure target else do
          previous <- readD memory offset
          pure (previous+0.006*(target-previous))
        writeD memory offset value
        pure value
  subLevel <- readD track flatSynthSubLevel
  subRatio <- readD track flatSynthSubRatio
  let subStep = noteStep*subRatio
  subPhase <- advance synthPhaseSub subStep
  !sub <- if subLevel == 0 then pure 0 else sine subPhase
  levelA <- readD track flatSynthLevelA
  levelB <- readD track flatSynthLevelB
  ratioA <- readD track flatSynthRatioA
  ratioB <- readD track flatSynthRatioB
  modRatio <- readD track flatSynthModRatio
  let stepA = noteStep*ratioA
      stepB = noteStep*ratioB
      stepMod = noteStep*modRatio
  phaseA <- advance synthPhaseA stepA
  phaseB <- advance synthPhaseB stepB
  phaseMod <- advance synthPhaseMod stepMod
  motionStep <- readD state stateWobbleStep
  !motion <- if initial then do
      fallback <- readD track flatWobbleStep
      onset <- peekByteOff memory (voiceOnsetFrame-voiceSynth)
      wrapPhase <$> automationIntegral plan track onset (onset+age) fallback
    else readD memory synthMotion
  writeD memory synthMotion (wrapPhase (motion+motionStep))
  pmBase <- control synthPm stateSynthPmIndex
  foldAmount <- control synthFold stateSynthFold
  driveAmount <- control synthDrive stateSynthDrive
  vowelBase <- control synthVowel stateSynthVowel
  if initial then pokeByteOff memory synthInitialized (1 :: Int32) else pure ()
  !body <- if levelA + levelB == 0 then pure 0 else do
    shapeA <- peekByteOff track flatSynthShapeA
    shapeB <- peekByteOff track flatSynthShapeB
    skew <- readD track flatSynthMotionSkew
    pmDepth <- readD track flatSynthPmDepth
    oscBPm <- readD track flatSynthOscBPm
    ringMix <- readD track flatSynthRingMix
    bias <- readD track flatSynthBias
    amountFormant <- readD track flatSynthFormant
    vowelDepth <- readD track flatSynthVowelDepth
    lowPassG <- readD scratch scratchFilterG
    damping <- readD state stateFilterDamping
    let motionLevel = beatEnvelope skew motion
        pmIndex = min 8 (pmBase + pmDepth*motionLevel)
        modHz = frequency*modRatio
        carrierHzA = frequency*ratioA
        carrierHzB = frequency*ratioB
        strongestPm = max 1 (abs oscBPm)
        budget = 14500 / (max 1 modHz * strongestPm)
        highestCarrier = max (if levelA > 0 then carrierHzA else 0)
                             (if levelB > 0 then carrierHzB else 0)
        bandwidth = highestCarrier + (1+pmIndex*strongestPm)*modHz
        bandwidthGuard = upperFade 4200 10800 bandwidth
        pmCycles = (min pmIndex budget * upperFade 12500 21000 modHz * bandwidthGuard) / (2*pi)
        ampA = levelA * upperFade 14500 21000 carrierHzA
        ampB = levelB * upperFade 14500 21000 carrierHzB
        colourHz = max (ampA*carrierHzA) (ampB*carrierHzB) + modHz*pmCycles
        distortionGuard = min bandwidthGuard (upperFade 1800 9800 colourHz)
        foldMix = foldAmount * distortionGuard
        drive = driveAmount * distortionGuard
        vowel = unit (vowelBase + vowelDepth*motionLevel)
    !mod0 <- if pmCycles == 0 then pure 0 else sine phaseMod
    !mod1 <- if pmCycles == 0 then pure 0 else sine (phaseMod+0.5*stepMod)
    let -- The phase travel sets the BLEP width even when PM reverses the carrier.
        pm0 = pmCycles*mod0
        pm1 = pmCycles*mod1
        pmDelta = pm1-pm0
        !blepA = min 0.45 (abs (0.5*stepA+pmDelta))
        !blepB = min 0.45 (abs (0.5*stepB+oscBPm*pmDelta))
        excitation !a !b !pm = do
          !sourceA <- if ampA == 0 then pure 0 else waveform sine shapeA (a+pm) blepA
          !sourceB <- if ampB == 0 then pure 0 else waveform sine shapeB (b+oscBPm*pm) blepB
          let aSignal = ampA*sourceA
              bSignal = ampB*sourceB
              added = (aSignal+bSignal) / max 1 (levelA+levelB)
              mixed = added + ringMix*(aSignal*bSignal-added)
              -- Bias affects curvature and creates even harmonics. No sound
              -- is produced by either shaper when its input is zero.
              !biased = mixed + 0.55*bias*mixed*mixed
          !folded <- if foldMix == 0 then pure biased else do
            turned <- sine (biased*(0.25+0.17*foldMix))
            pure (biased + unit foldMix*(turned-biased))
          let !signal = folded*(1+drive)/(1+0.9*drive*abs folded)
          pure signal
        {-# INLINE excitation #-}
    !evenSample <- excitation phaseA phaseB pm0
    !oddSample <- excitation (phaseA+0.5*stepA) (phaseB+0.5*stepB) pm1
    input <- decimate memory evenSample oddSample
    dc <- readD memory synthDC
    let nextDC = dc + 0.0034*(input-dc)
        clean = input-nextDC
    writeD memory synthDC nextDC
    !voiced <- if amountFormant == 0 then pure clean else do
      first <- svf memory synthFirstFormant (formantG (330+540*vowel)) 0.29 True clean
      second <- svf memory synthSecondFormant (formantG (2220-870*vowel)) 0.23 True clean
      let resonant = 0.53*first + 0.45*second
      pure (clean+amountFormant*(resonant-clean))
    svf memory synthLowPass lowPassG damping False voiced
  let limitedSub = subLevel * sub * upperFade 14500 21000 (frequency*subRatio)
      !output = 0.40*body + 0.38*limitedSub
  pure output
{-# INLINE renderSynth #-}

beatEnvelope :: Double -> Double -> Double
beatEnvelope skew phase =
  let progress = if phase < skew then phase/skew else (1-phase)/(1-skew)
  in progress*progress*(3-2*progress)
{-# INLINE beatEnvelope #-}

unit :: Double -> Double
unit = max 0 . min 1
{-# INLINE unit #-}

upperFade :: Double -> Double -> Double -> Double
upperFade low high value =
  let remaining = unit ((high-value)/(high-low))
  in remaining*remaining*(3-2*remaining)
{-# INLINE upperFade #-}

waveform :: (Double -> IO Double) -> Int32 -> Double -> Double -> IO Double
waveform sine shape input step
  | shape == fromIntegral (fromEnum Triangle) = pure (4*abs (phase-0.5)-1)
  | shape == fromIntegral (fromEnum Saw) = pure (2*phase-1-polyBlep phase step)
  | shape == fromIntegral (fromEnum Pulse) =
      let square = if phase < 0.5 then 1 else -1
      in pure (square + polyBlep phase step - polyBlep (wrapPhase (phase+0.5)) step)
  | otherwise = sine phase
  where !phase = wrapPhase input
{-# INLINE waveform #-}

-- Blackman-windowed 31-tap half-band FIR. The outside pair and alternate
-- samples are zero. Evaluate one output per two 96 kHz input samples.
decimate :: Ptr Word8 -> Double -> Double -> IO Double
decimate memory evenSample oddSample = do
  old <- peekByteOff memory synthHistoryIndex :: IO Int32
  let index = fromIntegral old :: Int
      sampleAt delay = readD memory (synthHistory + ((index+1-delay) .&. 31)*8)
      pair separation coefficient = do
        lower <- sampleAt (15-separation)
        upper <- sampleAt (15+separation)
        pure (coefficient*(lower+upper))
  writeD memory (synthHistory+index*8) evenSample
  writeD memory (synthHistory+(index+1)*8) oddSample
  pokeByteOff memory synthHistoryIndex (fromIntegral ((index+2) .&. 31) :: Int32)
  centre <- sampleAt 15
  a <- pair 1    0.3126362213157209
  b <- pair 3  (-0.09010775782740979)
  c <- pair 5    0.04010778965027653
  d <- pair 7  (-0.01791719660356764)
  e <- pair 9    0.007100922992971302
  f <- pair 11 (-0.00223030620457298)
  g <- pair 13   0.00041032667658172546
  pure (0.5*centre + a + b + c + d + e + f + g)
{-# INLINE decimate #-}

formantG :: Double -> Double
formantG frequency = let angle = pi*frequency/fromIntegral sampleRate in angle*(1+angle*angle/3)
{-# INLINE formantG #-}

svf :: Ptr Word8 -> Int -> Double -> Double -> Bool -> Double -> IO Double
svf memory integrators g damping bandPass input = do
  previousLow <- readD memory integrators
  previousBand <- readD memory (integrators+8)
  let band = (previousBand + g*(input-previousLow)) / (1+g*(g+damping))
      low = previousLow + g*band
  writeD memory integrators (2*low-previousLow)
  writeD memory (integrators+8) (2*band-previousBand)
  pure (if bandPass then damping*band else low)
{-# INLINE svf #-}
