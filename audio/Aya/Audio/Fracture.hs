{-# LANGUAGE BangPatterns #-}
-- | A phase-synchronous growl. Two oscillators excite three independently
-- scanned groups of harmonics. The bass sine never enters the distortion,
-- crossover or stereo network.
module Aya.Audio.Fracture (mixFracture) where

import Aya.Audio.Layout
import Aya.Audio.Oscillator (sineSample, wrapPhase)
import Aya.Audio.Plan (automationIntegral)
import Aya.Audio.Types (Frame, Waveform(..), sampleRate)
import Data.Bits ((.&.))
import Data.Int (Int32)
import Data.Word (Word8)
import Foreign (Ptr, peekByteOff, plusPtr, pokeByteOff)

-- Private offsets in the first 400 zeroed bytes at voiceSynth. Filters use
-- pairs of Double integrators. The two polyphase rings end at byte 399.
initialized, cursor, pitchPhase, subPhase, phaseA, phaseB, modPhase, phrasePhase,
  indexState, foldState, driveState, vowelState, previousInput, high1, high2,
  lowPass, sideHigh, diffuser1, diffuser2, diffuser3, diffuser4, reduction, oddRing, evenRing :: Int
initialized = 0
cursor = 4
pitchPhase = 8
subPhase = 16
phaseA = 24
phaseB = 32
modPhase = 40
phrasePhase = 48
indexState = 56
foldState = 64
driveState = 72
vowelState = 80
previousInput = 88
high1 = 96
high2 = 112
lowPass = 128
sideHigh = 144
diffuser1 = 160
diffuser2 = 168
diffuser3 = 176
diffuser4 = 184
reduction = 192
oddRing = 208
evenRing = 336

readD :: Ptr Word8 -> Int -> IO Double
readD = peekByteOff
{-# INLINE readD #-}

writeD :: Ptr Word8 -> Int -> Double -> IO ()
writeD = pokeByteOff
{-# INLINE writeD #-}

unit :: Double -> Double
unit = max 0 . min 1
{-# INLINE unit #-}

curve :: Double -> Double
curve x = x*x*(3-2*x)
{-# INLINE curve #-}

fade :: Double -> Double -> Double -> Double
fade low high hz = curve (unit ((high-hz)/(high-low)))
{-# INLINE fade #-}

-- The sweep and the return pass through the same vowel at different
-- speeds. A second, four-cycle phase changes their articulation.
gesture :: Double -> Double -> Double
gesture skew phase = curve (if phase < skew then phase/skew else (1-phase)/(1-skew))
{-# INLINE gesture #-}

mixFracture :: Ptr Double -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8
            -> Frame -> Double -> Double -> Double -> IO ()
mixFracture !table !plan !track !state !scratch !voice !age !hz !envelope !velocity = do
  let mem = voice `plusPtr` voiceSynth
      sine = sineSample table
      rate = fromIntegral sampleRate
      step = hz/rate
      elapsed = fromIntegral age/rate
  started <- peekByteOff mem initialized :: IO Int32
  let initial = started == 0
      advance at increment = do
        !p <- if initial then pure (wrapPhase (fromIntegral age*increment)) else readD mem at
        writeD mem at (wrapPhase (p+increment))
        pure p
      follow at source = do
        target <- readD state source
        !x <- if initial then pure target else do
          lastValue <- readD mem at
          pure (lastValue + 0.008*(target-lastValue))
        writeD mem at x
        pure x
  ratioA <- readD track flatSynthRatioA
  ratioB <- readD track flatSynthRatioB
  ratioMod <- readD track flatSynthModRatio
  ratioSub <- readD track flatSynthSubRatio
  levelSub <- readD track flatSynthSubLevel
  levelA <- readD track flatSynthLevelA
  levelB <- readD track flatSynthLevelB
  root <- advance pitchPhase step
  bottom <- advance subPhase (step*ratioSub)
  a <- advance phaseA (step*ratioA)
  b <- advance phaseB (step*ratioB)
  m <- advance modPhase (step*ratioMod)
  motionStep <- readD state stateWobbleStep
  !phrase <- if initial then do
      onset <- peekByteOff voice voiceOnsetFrame
      fallback <- readD track flatWobbleStep
      cycles <- automationIntegral plan track onset (onset+age) fallback
      pokeByteOff mem initialized (1 :: Int32)
      pure (wrapPhase (0.25*cycles))
    else readD mem phrasePhase
  writeD mem phrasePhase (wrapPhase (phrase+0.25*motionStep))
  pm <- follow indexState stateSynthPmIndex
  folding <- follow foldState stateSynthFold
  drive <- follow driveState stateSynthDrive
  vowel <- follow vowelState stateSynthVowel
  !sub <- if levelSub == 0 then pure 0 else sine bottom
  let weight = 0.34*levelSub*fade 16000 22000 (hz*ratioSub)*sub
      gain = envelope*velocity
      mix mid side = do
        l <- readD scratch scratchL
        r <- readD scratch scratchR
        writeD scratch scratchL (l + gain*(weight+mid+side))
        writeD scratch scratchR (r + gain*(weight+mid-side))
  if levelA+levelB == 0 then mix 0 0 else do
    shapeA <- peekByteOff track flatSynthShapeA
    shapeB <- peekByteOff track flatSynthShapeB
    depth <- readD track flatSynthPmDepth
    depthB <- readD track flatSynthOscBPm
    ring <- readD track flatSynthRingMix
    bias <- readD track flatSynthBias
    formant <- readD track flatSynthFormant
    sweep <- readD track flatSynthVowelDepth
    skew <- readD track flatSynthMotionSkew
    brightness <- readD track flatTone
    resonance <- readD track flatResonance
    cutoff <- readD scratch scratchFilterG
    !drift <- sine (phrase+0.13)
    let motion = wrapPhase (4*phrase)
        opening = gesture skew motion
        mouth = unit (vowel+sweep*opening)
        snap = max 0 (1-elapsed/0.032)
        strike = snap*snap*snap
        index = min 8 (pm+depth*opening)
        modHz = ratioMod*hz
        -- Ease PM and the higher partials out before a high note or a
        -- large ratio forces the excitation past its spectral budget.
        upperA = hz*ratioA + modHz*(1+index)
        upperB = hz*ratioB + modHz*(1+abs depthB*index)
        pmA = index*fade 4300 13500 upperA/(2*pi)
        pmB = index*depthB*fade 4300 13500 upperB/(2*pi)
        ampA = levelA*fade 16000 21500 (hz*ratioA)
        ampB = levelB*fade 16000 21500 (hz*ratioB)
        scale = max 1 (levelA+levelB)
        active = min 1 (ampA+ampB)
        guardHz = max (if ampA == 0 then 0 else upperA) (if ampB == 0 then 0 else upperB)
        colour = fade 1800 9800 guardHz
        foldMix = colour*folding/(1+folding)
        rasp = brightness*(0.26+0.74*opening+0.45*strike)
        first = 270 + 660*mouth + 60*bias + 145*strike
        second = 980 + 1640*(1-mouth)*(1-mouth) + 250*drift + 510*strike
        edge = 2010 + 2050*mouth + 690*drift + 2100*strike
        excitation offset = do
          let p = root + offset*step
          !modulator <- sine (m+offset*step*ratioMod)
          !sa <- oscillator sine shapeA (a+offset*step*ratioA+pmA*modulator) upperA
          !sb <- oscillator sine shapeB (b+offset*step*ratioB+pmB*modulator) upperB
          let x = ampA*sa
              y = ampB*sb
              blend = (x+y)/scale
              dry = blend + ring*colour*(1.6*x*y-blend)
              biased = dry + 0.4*bias*colour*dry*dry
          !turned <- sine ((0.25+0.18*folding)*biased)
          !pulse <- sine (p+0.25)
          let torn = biased+foldMix*(turned-biased)
              scratchPhase = colour*(0.045*drift + 0.16*pmA*modulator + 0.11*torn)
              aperture = 1 + (0.82-0.54*resonance)*pulse + 0.21*(2*pulse*pulse-1)
          !chest <- packet sine hz p first (0.26+scratchPhase)
          !throat <- packet sine hz p second (0.73-1.6*scratchPhase)
          !teeth <- packet sine hz p edge (0.11+2.3*scratchPhase)
          let voiceBands = aperture*(0.53*chest + 0.37*throat + 0.28*rasp*teeth)
              body = (1-0.53*formant)*torn + active*formant*voiceBands
              -- A brief descending scrape before the first open vowel.
              t = elapsed+offset/rate
          !attack <- if strike == 0 then pure 0 else sine (t*(6900-94000*t))
          let bite = active*brightness*strike*0.38*attack
          pure $! (1.35+0.82*drive*colour)*(body+bite)
        {-# INLINE excitation #-}
    !u <- excitation 0
    !v <- excitation 0.5
    lastInput <- readD mem previousInput
    writeD mem previousInput v
    let shape = saturate (fade 9800 13000 guardHz)
    signal <- decimate mem (shape lastInput u) (shape u v)
    -- Fourth-order Butterworth high pass at 125 Hz. The separate sine
    -- gives the musician a stable, centred root under a moving spectrum.
    let crossover = tan (pi*125/rate)
    lower <- filterTPT mem high1 High crossover 1.8477590650225735 signal
    body <- filterTPT mem high2 High crossover 0.7653668647301796 lower
    centre <- filterTPT mem lowPass Low cutoff (1.65-0.94*resonance) body
    focus <- filterTPT mem sideHigh High (tan (pi*620/rate)) (sqrt 2) centre
    s1 <- allPass mem diffuser1 (-0.90+0.035*drift) focus
    s2 <- allPass mem diffuser2 (-0.74-0.12*opening) s1
    s3 <- allPass mem diffuser3 (-0.62+0.22*drift) s2
    side <- allPass mem diffuser4 (-0.27-0.31*mouth) s3
    let accent = 0.68+0.32*opening+0.18*strike
        midLevel = 0.36*accent*centre
        sideLevel = (0.068+0.055*brightness)*accent*side
    headroom <- reserveBass mem (abs midLevel+abs sideLevel)
    mix (headroom*midLevel) (headroom*sideLevel)
{-# NOINLINE mixFracture #-}

-- The smoothed crossfade aligns both carriers at the centre of each
-- pitch period. The aperture adds only two sideband pairs at rest.
packet :: (Double -> IO Double) -> Double -> Double -> Double -> Double -> IO Double
packet sine hz phase centre shift = do
  let partial = max 3 (centre/hz)
      lower = fromIntegral (floor partial :: Int)
      cross = curve (partial-lower)
      gain = fade 11500 19000 ((partial+3)*hz)
  !x <- sine (phase*lower+shift)
  !y <- sine (phase*(lower+1)+shift)
  pure $! gain*(x+cross*(y-x))
{-# INLINE packet #-}

-- Finite Fourier series instead of discontinuous waveforms under PM.
oscillator :: (Double -> IO Double) -> Int32 -> Double -> Double -> IO Double
oscillator sine shape phase upper = do
  !s <- sine phase
  if shape == fromIntegral (fromEnum Sine) then pure s else do
    !c <- sine (phase+0.25)
    let s2 = 2*s*c
        s3 = 2*c*s2-s
        s4 = 2*c*s3-s2
        s5 = 2*c*s4-s3
        overtones
          | shape == fromIntegral (fromEnum Saw) = 0.5*s2+s3/3+0.25*s4+0.2*s5
          | shape == fromIntegral (fromEnum Pulse) = s3/3+0.2*s5
          | otherwise = -s3/9+0.04*s5
    pure $! s + fade 2200 4800 upper*overtones
{-# INLINE oscillator #-}

-- Average x/sqrt(1+x^2) over the straight line between samples. Cancelling
-- (b-a) in the divided difference of sqrt(1+x^2) handles equal inputs too.
-- Crossfade to a linear average in the highest register, where even a
-- soft curve can fold its upper harmonics into the audible band at 96 kHz.
saturate :: Double -> Double -> Double -> Double
saturate amount a b =
  let wet = (a+b)/(sqrt (1+a*a)+sqrt (1+b*b))
      dry = 0.35*(a+b)
  in dry + amount*(wet-dry)
{-# INLINE saturate #-}

-- max(|m+s|, |m-s|) = |m|+|s|. A linked, soft-knee gain reduction leaves
-- both channels under 0.65 before the independent 0.34 sine is added.
-- Release the gain over several milliseconds to avoid shaping every peak.
reserveBass :: Ptr Word8 -> Double -> IO Double
reserveBass mem peak = do
  previous <- readD mem reduction
  let excess = peak-0.56
      required
        | excess <= 0 = 0
        | otherwise = 1 - (0.56 + 0.09*excess/sqrt (0.09*0.09+excess*excess))/peak
      next = max required (0.997*previous)
  writeD mem reduction next
  pure $! 1-next
{-# INLINE reserveBass #-}

-- 31-tap Blackman half-band FIR at 96 kHz. The odd ring supplies seven
-- symmetric pairs. Store only the latest eight even samples, whose sole
-- contribution is the centre tap. Delays count pairs from the newest odd.
decimate :: Ptr Word8 -> Double -> Double -> IO Double
decimate mem evenSample oddSample = do
  position <- peekByteOff mem cursor :: IO Int32
  let i = fromIntegral position :: Int
      oddAt delay = oddRing + 8*((i-delay) .&. 15)
      evenAt delay = evenRing + 8*((i-delay) .&. 7)
      pair n coefficient = do
        a <- readD mem (oddAt n)
        b <- readD mem (oddAt (15-n))
        pure (coefficient*(a+b))
  writeD mem (evenAt 0) evenSample
  writeD mem (oddAt 0) oddSample
  pokeByteOff mem cursor ((position+1) .&. 15)
  centre <- readD mem (evenAt 7)
  a <- pair 7   0.3126362213157209
  b <- pair 6 (-0.09010775782740979)
  c <- pair 5   0.04010778965027653
  d <- pair 4 (-0.01791719660356764)
  e <- pair 3   0.007100922992971302
  f <- pair 2 (-0.00223030620457298)
  g <- pair 1   0.00041032667658172546
  pure $! 0.5*centre+a+b+c+d+e+f+g
{-# INLINE decimate #-}

data Response = Low | High

filterTPT :: Ptr Word8 -> Int -> Response -> Double -> Double -> Double -> IO Double
filterTPT mem addr response g damping input = do
  oldLow <- readD mem addr
  oldBand <- readD mem (addr+8)
  let band = (oldBand+g*(input-oldLow))/(1+g*(g+damping))
      low = oldLow+g*band
  writeD mem addr (2*low-oldLow)
  writeD mem (addr+8) (2*band-oldBand)
  pure $! case response of
    Low -> low
    High -> input-low-damping*band
{-# INLINE filterTPT #-}

allPass :: Ptr Word8 -> Int -> Double -> Double -> IO Double
allPass mem at gain input = do
  previous <- readD mem at
  let output = previous+gain*input
  writeD mem at (input-gain*output)
  pure output
{-# INLINE allPass #-}
