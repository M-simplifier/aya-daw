{-# LANGUAGE BangPatterns #-}
module Aya.Audio.Voices
  ( expressiveInstrument, updateExpression, expressiveSample ) where

import Aya.Audio.Layout
import Aya.Audio.Oscillator (advancePhase, polyBlep, sineSample, sineUnit, wrapPhase)
import Aya.Audio.Plan (automationValue)
import Aya.Audio.Types (Frame, Instrument(Choir,Bowed,Glass), Parameter(Expression,Vowel), sampleRate)
import Data.Bits (shiftR)
import Data.Int (Int32)
import Data.Word (Word8, Word64)
import Foreign (Ptr, peekByteOff, plusPtr, pokeByteOff)

choir, bowed, glass :: Int32
choir = fromIntegral (fromEnum Choir)
bowed = fromIntegral (fromEnum Bowed)
glass = fromIntegral (fromEnum Glass)

expressiveInstrument :: Int32 -> Bool
expressiveInstrument kind = kind == choir || kind == bowed || kind == glass
{-# INLINE expressiveInstrument #-}

-- The track's synth controls, like the voice's synth memory, are exclusive
-- to its current instrument. A control tick sets targets, never filter state.
pressureTarget :: Int
pressureTarget = stateSynthDrive

updateExpression :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Frame -> IO ()
updateExpression plan track state frame = do
  baseVowel <- readD track flatSynthVowel
  automationValue plan track Vowel frame baseVowel >>= writeD state stateSynthVowel
  automationValue plan track Expression frame 0.6 >>= writeD state pressureTarget
{-# INLINE updateExpression #-}

-- Private offsets from voiceSynth. The kernel clears the region on a new
-- note or instrument change. Each bank has room for five TPT resonators.
started, pressure, slowPressure, colour, vowel, wind, grain, phases,
  centreBank, leftBank, rightBank, sampleLeft, sampleRight :: Int
started = 0
pressure = 8
slowPressure = 16
colour = 24
vowel = 32
wind = 40
grain = 48
phases = 56
centreBank = 104
leftBank = 184
rightBank = 264
sampleLeft = 344
sampleRight = 352

readD :: Ptr Word8 -> Int -> IO Double
readD = peekByteOff
{-# INLINE readD #-}

writeD :: Ptr Word8 -> Int -> Double -> IO ()
writeD = pokeByteOff
{-# INLINE writeD #-}

-- The stereo return crosses a non-inlined boundary through the note's own
-- scratch. No boxed stereo pair has to escape into the per-sample loop.
expressiveSample :: Ptr Double -> Ptr Word8 -> Ptr Word8 -> Int32 -> Frame -> Frame
                 -> Double -> Double -> Double -> IO (Double,Double)
expressiveSample table state voice kind age releaseAge hz tone noise = do
  let memory = plusPtr voice voiceSynth
  perform table state voice kind age releaseAge hz tone noise
  (,) <$> readD memory sampleLeft <*> readD memory sampleRight
{-# INLINE expressiveSample #-}

-- A shared gesture has two time scales. Energy already in the body follows
-- pressure slowly. A new stroke (or a breath catching) is audible when the
-- player's faster control departs from that stored energy.
data Gesture = Gesture
  { firstSample :: !Bool
  , elapsed :: !Double
  , pitch :: !Double
  , phaseSeed :: !Double
  , effort :: !Double
  , brightness :: !Double
  , swelling :: !Double
  , lettingGo :: !Double
  , drift :: !Double
  , friction :: !Double
  , air :: !Double
  }

perform :: Ptr Double -> Ptr Word8 -> Ptr Word8 -> Int32 -> Frame -> Frame
        -> Double -> Double -> Double -> IO ()
perform !table !state !voice !kind !age !releaseAge !hz !tone !noise = do
  let memory = plusPtr voice voiceSynth
  initialized <- peekByteOff memory started :: IO Int32
  let initial = initialized == 0
      follow offset speed target
        | initial = writeD memory offset target >> pure target
        | otherwise = smooth memory offset speed target
  pressureNow <- readD state pressureTarget >>= follow pressure 0.003
  pressureThen <- follow slowPressure 0.00028 pressureNow
  timbre <- follow colour 0.003 tone
  windNoise <- smooth memory wind 0.00042 noise
  grainNoise <- smooth memory grain 0.075 noise
  identity <- peekByteOff voice voiceId :: IO Word64
  velocity <- readD voice voiceVelocity
  let key = identity * 0x9e3779b97f4a7c15
      release = ease (fromIntegral releaseAge / (0.092*rate))
      gesture = Gesture
        { firstSample = initial
        , elapsed = fromIntegral age / rate
        , pitch = hz
        , phaseSeed = fromIntegral (shiftR key 11) / 9007199254740992
        , effort = pressureNow
        , brightness = 0.55*timbre + 0.27*pressureNow + 0.18*velocity
        , swelling = unit (3.5*(pressureNow-pressureThen))
        , lettingGo = max release (unit (3.5*(pressureThen-pressureNow)))
        , drift = max (-1) (min 1 (44*windNoise))
        , friction = grainNoise-windNoise
        , air = noise-grainNoise
        }
  pokeByteOff memory started (1 :: Int32)
  if kind == choir then do
    mouth <- readD state stateSynthVowel >>= follow vowel 0.0016
    sing table memory gesture mouth
  else if kind == bowed then
    drawBow table memory gesture
  else
    rubGlass table memory gesture pressureThen
{-# NOINLINE perform #-}

rate :: Double
rate = fromIntegral sampleRate

unit :: Double -> Double
unit = min 1 . max 0
{-# INLINE unit #-}

ease :: Double -> Double
ease input = let x = unit input in x*x*(3-2*x)
{-# INLINE ease #-}

blend :: Double -> Double -> Double -> Double
blend amount lo hi = lo + amount*(hi-lo)
{-# INLINE blend #-}

smooth :: Ptr Word8 -> Int -> Double -> Double -> IO Double
smooth memory offset coefficient target = do
  previous <- readD memory offset
  let !next = blend coefficient previous target
  writeD memory offset next
  pure next
{-# INLINE smooth #-}

-- A rounded triangle for slow movements, in cycles. Oscillator phase is
-- accumulated separately, so a new pitch never rescales the note's past.
wave :: Double -> Double
wave cycles =
  -- Every modulation clock starts above -1. Offsetting by one cycle
  -- lets truncation take the fractional part on either side of zero.
  let positive = 1+cycles
      y = 1-4*abs (positive-fromIntegral (truncate positive :: Int)-0.5)
  in y*(2-abs y)
{-# INLINE wave #-}

advance :: Ptr Word8 -> Gesture -> Int -> Double -> Double -> IO Double
advance memory gesture index origin hz = do
  let offset = phases+index*8
  !phase <- if firstSample gesture
    then pure (wrapPhase (origin + elapsed gesture*hz))
    else readD memory offset
  let next = phase+hz/rate
  writeD memory offset (next-fromIntegral (truncate next :: Int))
  pure phase
{-# INLINE advance #-}

-- Trapezoidal-integrator band pass with unity gain at resonance. All body
-- poles are below 6 kHz. The small-angle warp includes the cubic and quintic
-- terms of tan, so moving a vowel does not require libm calls per sample.
resonance :: Ptr Word8 -> Int -> Double -> Double -> Double -> IO Double
resonance memory offset hz width source = do
  low <- readD memory offset
  band <- readD memory (offset+8)
  let angle = pi*hz/rate
      square = angle*angle
      g = angle*(1 + square*(1/3+square*(2/15)))
      damping = width/hz
      b = (band + g*(source-low)) / (1+g*(g+damping))
      l = low+g*b
  writeD memory offset (2*l-low)
  writeD memory (offset+8) (2*b-band)
  pure (damping*b)
{-# INLINE resonance #-}

stereo :: Ptr Word8 -> Double -> Double -> Double -> Double -> IO ()
stereo memory level centre left right = do
  writeD memory sampleLeft (level*(centre+left+0.21*right))
  writeD memory sampleRight (level*(centre+right+0.21*left))
{-# INLINE stereo #-}

-- The closed glottis is quiet. Two smooth pulses with equal area and
-- opposite sign describe opening and closure. Faster closure lifts the upper
-- partials without imposing a second fundamental on a slowly changing pitch.
glottis :: Double -> Double -> Double -> Double
glottis hz light phase =
  let pulse width position =
        let x = position/width
            y = x*(1-x)
        in 30*y*y/width
      close = max 0.014 (min 0.28 (hz*(0.00042-0.00027*light)))
  in if phase < 0.39 then 0.175*pulse 0.39 phase
     else if phase < 0.39+close then -0.175*pulse close (phase-0.39)
     else 0
{-# INLINE glottis #-}

-- Interpolate in vocal-tract resonance space.
-- The thresholds are U -> O -> A -> E -> I, in that order.
vowelPath :: Double -> Double -> Double -> Double -> Double -> Double -> Double
vowelPath position u o a e i
  | position < 0.25 = blend (4*position) u o
  | position < 0.5 = blend (4*position-1) o a
  | position < 0.75 = blend (4*position-2) a e
  | otherwise = blend (4*position-3) e i
{-# INLINE vowelPath #-}

-- Keep a direct fundamental available when the first resonance sits between
-- two harmonics. Each pair shares a tract but carries two distinct pitches.
data Phonation = Phonation
  { closureWave :: !Double
  , fundamentalWave :: !Double
  }

sing :: Ptr Double -> Ptr Word8 -> Gesture -> Double -> IO ()
sing table memory g mouth = do
  let t = elapsed g
      hz = pitch g
      light = brightness g
      seed = phaseSeed g
      dynamic = effort g
      onset = 1-ease (t/0.108)
      liftOff = lettingGo g
      vibrato = (0.17+0.83*ease ((t-0.085)/0.22)) * (9+24*dynamic)
      aspiration = 0.42*onset + 0.08*swelling g + 0.31*liftOff
      speech = 1-ease ((hz-1150)/1200)
      -- The two small wings enter after the central pair, with independent
      -- timing, tuning, vibrato and glottal phase. Seed belongs to the note.
      singer index cents speed delay phase0 = do
        let turn = phase0 + seed*(1+0.17*fromIntegral index)
            slow = wave (turn + t*(speed*0.14))
            shake = wave (turn + t*speed + 0.12*slow)
            tremor = wave (turn*9+t*(27+speed)+0.11*shake)
            flutter = 7*slow + 3.2*tremor + (7+0.35*cents)*drift g
            bend = cents + flutter + vibrato*shake
                 + (12+0.9*cents)*friction g - onset*(60-33*slow) - 21*liftOff
            voiceHz = hz*(1+bend*0.00057762)
            start = ease ((t-0.008-delay*(0.75+0.5*seed))/0.039)
        phase <- advance memory g index turn voiceHz
        root <- sineUnit table (advancePhase phase 0.18)
        let pulse = glottis voiceHz (light*(0.91+0.07*slow+0.08*drift g)) phase
            volume = start*(1+0.13*slow+0.081*shake+0.041*tremor)*(1-0.64*liftOff)
        pure (Phonation (volume*speech*pulse) (volume*root))
      {-# INLINE singer #-}
      height = ease ((hz-130)/340)
      scale = 0.94+0.125*height+0.028*drift g
      r1 = vowelPath mouth 335 487 765 503 316 * (1-0.32*onset-0.15*liftOff)
      r2 = vowelPath mouth 818 947 1190 1960 2270 * (1-0.16*onset-0.08*liftOff)
      r3 = vowelPath mouth 2210 2400 2590 2620 2940
      rounded = 1-ease (mouth*4)
      front = ease ((mouth-0.54)/0.41)
      throat bank size lead supportLevel partner breathNoise = do
        let source = closureWave lead + supportLevel*closureWave partner + breathNoise
            root = fundamentalWave lead + supportLevel*fundamentalWave partner
            f1 = min 1700 (max (1.025*hz) (size*scale*r1*(0.93+0.11*dynamic)))
            f2 = max (min 1900 (1.6*hz)) (size*scale*r2)
            detuning = unit ((f1-hz)/(80+0.21*hz))
            support = 0.073 + 0.11*detuning + 0.175*(1-speech) + 0.06*rounded
        first <- resonance memory bank f1 (82+0.18*hz) source
        second <- resonance memory (bank+16) f2 (131+0.21*hz) source
        third <- resonance memory (bank+32) (size*scale*r3) (248+0.21*hz) source
        ring <- resonance memory (bank+48) (size*scale*3280) 392 source
        let sparkle = (0.065 + light*light*0.28)*(1-0.75*rounded+0.25*front)
            edge = (0.22+0.26*light)*(1-0.52*rounded+0.46*front)
        pure (support*root + 0.66*first - edge*second + sparkle*(third-0.66*ring))
      {-# INLINE throat #-}
      breath = 0.041 + 0.06*(1-dynamic) + aspiration
      whisper = breath*(air g + 0.74*friction g)
  centreLead <- singer 0 0 5.31 0 0
  centreSecond <- singer 1 4.1 4.73 0.011 0.57
  leftLead <- singer 2 (-19) 5.76 0.021 0.38
  leftSecond <- singer 3 11.9 4.97 0.051 0.89
  rightLead <- singer 4 16.4 5.48 0.025 0.16
  rightSecond <- singer 5 (-12) 4.41 0.037 0.73
  centre <- throat centreBank 1 centreLead 0.76 centreSecond whisper
  left <- throat leftBank 0.951 leftLead 0.84 leftSecond (breath*friction g)
  right <- throat rightBank 1.048 rightLead 0.88 rightSecond (breath*(2*abs (air g)-0.96))
  aspirated <- resonance memory (centreBank+64) 3420 1960 whisper
  highAir <- resonance memory (leftBank+64) 5420 1120 whisper
  let level = (0.04+0.21*dynamic)*min 1 (6*dynamic)
      airLeak = (0.22+0.2*liftOff)*aspirated+0.15*highAir
  stereo memory level (centre+airLeak) (0.73*left) (0.73*right)
{-# INLINE sing #-}

-- Near-periodic slip supplies a saw-like bridge force. Its rounded corner
-- narrows on a forceful stroke. A second, weaker travelling edge depends on
-- bow position. Body resonances are anchored to the instrument's register.
drawBow :: Ptr Double -> Ptr Word8 -> Gesture -> IO ()
drawBow table memory g = do
  let t = elapsed g
      hz = pitch g
      seed = phaseSeed g
      light = brightness g
      dynamic = effort g
      onset = 1-ease (t/0.086)
      off = lettingGo g
      strike = max onset (swelling g)
      stroke = wave (t*0.82+seed)
      touch = unit (light+0.42*(dynamic-0.65)+0.18*strike+0.045*stroke-0.55*off)
      bite = (0.025+0.35*strike+0.046*dynamic) * (1-0.83*off)
      contact = bite*(0.25*air g+1.4*friction g)
      vibrato = ease ((t-0.064)/0.22)*(4+20*dynamic)*(1-0.45*off)
      player index cents speed offset delay = do
        let phase0 = seed*(1.2+offset)+offset
            motion = wave (phase0+speed*t + 0.064*wave (0.93*t+phase0))
            bend = cents+vibrato*motion + 2.9*drift g - onset*(9+6*stroke)
            stringHz = hz*(1+bend*0.00057762)
            point = 0.038+0.13*(1-touch)+0.016*motion+0.009*stroke
            step = min 0.46 (stringHz*(0.000035+0.00026*(1-touch)*(1-touch)))
            edge x = 2*x-1-polyBlep x step
            bright = 1-ease ((hz-1800)/3000)
        phase <- advance memory g index phase0 stringHz
        root <- sineUnit table phase
        let shake = stringHz*0.000024*friction g
            force = edge (wrapPhase (phase+shake)) - (0.19+0.29*touch)*edge (advancePhase phase point)
            bowing = bright*(0.69+0.26*touch)*force - (0.18+0.57*(1-bright))*root
        pure (ease ((t-delay)/0.012)*(1+0.034*motion)*bowing)
      {-# INLINE player #-}
      size = 0.37+0.63*ease ((hz-76)/175)
      body bank spread source = do
        let mode offset centre width =
              resonance memory (bank+offset) (centre*size*spread) (width*size) source
        cavity <- mode 0 281 63
        wood <- mode 16 447 71
        plate <- mode 32 552 86
        bridge <- resonance memory (bank+48) ((1740+910*size)*spread) 1180 source
        sheen <- resonance memory (bank+64) (4160*spread) 1660 source
        pure (0.33*source + 0.49*cavity + 0.51*wood + 0.38*plate
            + (0.26+0.94*touch)*bridge + (0.09+0.55*touch*touch)*sheen)
      {-# INLINE body #-}
  solo <- player 0 0 5.76 0.22 0
  near <- player 1 (-7.4) 5.04 0.68 0.011
  far <- player 2 7.2 6.27 0.49 0.018
  centre <- body centreBank 1 (solo+contact)
  left <- body leftBank 0.977 (near+0.68*contact)
  right <- body rightBank 1.026 (far-0.49*contact)
  let level = (0.067+0.265*dynamic)*min 1 (6*dynamic)
      swell = 1+0.045*stroke+0.042*drift g
  stereo memory (level*swell) centre (0.56*left) (0.56*right)
{-# INLINE drawBow #-}

-- In sustained contact the fundamental and its locked harmonics dominate.
-- New contact also excites a short pair of free, inharmonic bowl modes.
-- The two directions of the lowest flexural mode are very slightly split.
rubGlass :: Ptr Double -> Ptr Word8 -> Gesture -> Double -> IO ()
rubGlass table memory g stored = do
  let hz = pitch g
      t = elapsed g
      light = brightness g
      seed = phaseSeed g
      dynamic = effort g
      off = lettingGo g
      striking = max (1-ease (t/0.29)) (swelling g)
      turning = wave (t*0.64 + seed)
      pull = 1+0.00057*(0.82*drift g+0.47*turning)
      carrier = hz*pull
      split = min 3.2 (0.0018*hz+0.11)
      partial frequency phase = do
        value <- sineSample table phase
        pure (value*(1-ease ((frequency-16400)/5400)))
      {-# INLINE partial #-}
  mainPhase <- advance memory g 0 seed carrier
  otherPhase <- advance memory g 1 (seed+0.21) (carrier+split)
  highPhase <- advance memory g 2 (seed*2) (2.43*hz)
  haloPhase <- advance memory g 3 (seed*3) (4.36*hz)
  fundamental <- sineUnit table mainPhase
  partner <- sineUnit table otherPhase
  second <- partial (2*carrier) (2*mainPhase+0.12)
  third <- partial (3*carrier) (3*mainPhase+0.35)
  fifth <- partial (5*carrier) (5*mainPhase+0.16)
  bowl <- partial (2.43*hz) highPhase
  halo <- partial (4.36*hz) haloPhase
  scrape <- resonance memory centreBank (min 5500 (670+2.43*hz)) 520 (air g)
  let contact = light*(1-off)*(0.56+0.44*dynamic)
      bloom = ease (t/(0.086-0.048*dynamic))
      rim = (0.037+0.24*contact)*second + contact*(0.15*third + 0.078*light*fifth)
      rasp = contact*(0.026+0.18*striking)*(scrape+0.28*friction g)
      attack = (0.071+0.48*light)*striking
      radiating = bloom*(0.95+0.042*turning)*fundamental
      beat = bloom*(0.245+0.058*turning)*partner
      level = (0.23*stored+0.15*dynamic)
  stereo memory level (radiating+beat+rim+rasp)
    (0.21*beat+attack*(bowl+0.23*halo))
    (-0.36*beat+attack*(0.48*bowl+0.55*halo))
{-# INLINE rubGlass #-}
