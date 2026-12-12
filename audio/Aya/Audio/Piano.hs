{-# LANGUAGE BangPatterns #-}
module Aya.Audio.Piano (pianoSample, updatePedal) where

import Aya.Audio.Layout
import Aya.Audio.Oscillator (advancePhase, sineUnit)
import Aya.Audio.Plan (automationValue)
import Aya.Audio.Types (Frame, Parameter(Pedal), sampleRate)
import Control.Monad (when)
import Data.Int (Int32)
import Data.Word (Word8)
import Foreign (Ptr, peekByteOff, plusPtr, pokeByteOff)

-- A key owns a small bank of inharmonic, decaying modes. The hammer sets
-- their initial velocities once. Retuning changes phase increments without
-- striking again. Pedal motion controls the energy that survives contact.
rate :: Double
rate = fromIntegral sampleRate

unit :: Double -> Double
unit = min 1 . max 0
{-# INLINE unit #-}

square :: Double -> Double
square x = x*x

readD :: Ptr Word8 -> Int -> IO Double
readD = peekByteOff
{-# INLINE readD #-}

writeD :: Ptr Word8 -> Int -> Double -> IO ()
writeD = pokeByteOff
{-# INLINE writeD #-}

-- An instrument owns the synth lanes of its track while it is installed.
pedalTarget :: Int
pedalTarget = stateSynthDrive

updatePedal :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Frame -> IO ()
updatePedal plan track state frame =
  automationValue plan track Pedal frame 0 >>= writeD state pedalTarget
{-# INLINE updatePedal #-}

-- Private byte offsets from voiceSynth. The four contiguous mode groups
-- occupy at most 56 * 48 bytes after the 256-byte header. No pointers are
-- retained, so a playback checkpoint owns every sample of the decay.
centreEnd, leftEnd, rightEnd, airEnd, firstMode, modeSize :: Int
centreEnd = 0
leftEnd = 4
rightEnd = 8
airEnd = 12
firstMode = 256
modeSize = 32

strength, pedal, damper, loss, contact, width, position, fast, strike,
  dust, felt, bodyLow, bodyHigh, bridge, outL, outR, initialPitch, treble,
  crown, rim, ribs, plate :: Int
strength = 16
pedal = 24
damper = 32
loss = 40
contact = 48
width = 56
position = 64
fast = 72
strike = 80
dust = 88
felt = 96
bodyLow = 104
bodyHigh = 120
bridge = 136
outL = 152
outR = 160
initialPitch = 168
treble = 176
crown = 192
rim = 208
ribs = 224
plate = 240

-- Retuning needs the ratio and damping. Keep them out of the common
-- rotation loop, indexed from the corresponding 32-byte oscillator.
pitchData :: Int -> Int
pitchData offset = firstMode + 56*modeSize + (offset-firstMode) `quot` 2
{-# INLINE pitchData #-}

-- Amplitudes are ratios to the first mode of a free string. The fundamental
-- itself stays at the exact score frequency, even in non-octave tunings.
data Key = Key
  { pitch :: !Double
  , hardness :: !Double
  , stiffness :: !Double
  , hammerPoint :: !Double
  , contactBand :: !Double
  , unison :: !Double
  , register :: !Double
  , variation :: !Double
  , octave :: !Double
  }

keyFor :: Double -> Double -> Double -> Double -> Key
keyFor hz velocity tone seed = Key hz hard b point band split high seed (logBase 2 (hz/196))
  where
    hard = unit (0.74*velocity + 0.46*tone - 0.11 + 0.016*seed)
    high = hz / (hz+420)
    b = 0.00014 + 0.00036/(1+square (hz/49)) + min 0.014 (0.00027*square (hz/440))
    point = 0.123 + 0.009*sin (0.079*hz) - 0.057*high*high + 0.002*seed
    band = 1170 + 1.21*hz + (6250 + 1.06*hz)*hard*hard
    split = 0.00062 + 0.086/(hz+60) + 0.00022*sin (0.33*hz)

-- The bridge and board privilege some modes and suppress others. Their
-- response depends on the actual mode frequency, not MIDI key numbers.
radiation :: Double -> Double
radiation f =
  (0.71+0.29*f*f/(f*f+81*81))
  * (0.91 + peak 112 20 0.20 + peak 219 33 0.15 + peak 510 111 0.14
          + peak 2350 750 0.23 + 0.10*sin (0.044*f) + 0.08*sin (0.093*f))
  where
    peak centre halfWidth gain = gain / (1+square ((f-centre)/halfWidth))

-- Each coupled group has a different loss and a small tuning split. Most
-- high modes belong to the prompt sound. Only the strong lower modes keep
-- beating in the two side groups long after the hammer has rebounded.
data Family = Direct | LeftString | RightString | Sympathetic

data Mode = Mode !Double !Double !Double !Double

-- Fit broad register changes in the measured piano spectra described by
-- Fletcher, Blackham & Stratton (1962), tables II-VII. These are smooth
-- voicing curves for our own instrument. The bass speaks through modes
-- well above the fundamental, and the third often outlives the second.
profile :: Double -> Int -> Double
profile oct k = case k of
  1 -> blend 0.23 0.66 0.76 1.00 1.00
  2 -> blend 0.39 0.64 0.76 0.15 0.074
  3 -> blend 0.75 0.67 0.53 0.21 0.088
  4 -> blend 0.34 0.25 0.13 0.047 0.025
  5 -> blend 0.24 0.32 0.14 0.084 0.031
  6 -> blend 0.19 0.45 0.18 0.043 0.019
  7 -> blend 0.22 0.39 0.12 0.051 0.012
  _ -> blend 0.43 0.19 0.053 0.020 0.010 * exp (-0.152*abs (fromIntegral k-12))
  where
    blend a b c d e
      | oct < -1 = mix (oct+2) a b
      | oct < 0 = mix (oct+1) b c
      | oct < 1 = mix oct c d
      | oct < 2 = mix (oct-1) d e
      | otherwise = e/(1+max 0 (oct-2)*if k==1 then 0 else 0.56)
    mix t a b = a*((b/a) ** unit t)

stringMode :: Key -> Family -> Int -> Mode
stringMode key family number = Mode ratio initial decay phase
  where
    hz = pitch key
    n = fromIntegral number
    b = stiffness key
    high = register key
    hard = hardness key
    natural = n * sqrt ((1+b*n*n)/(1+b))
    split = unison key * (1 + 0.29*sin (2.7*n) + 0.028*n*n)
    -- A weak split also models transverse polarisations of a single string.
    pair = unit ((hz-49)/50)
    triple = unit ((hz-129)/55)
    (ratio, gain, speed, shift) = case family of
      Direct -> (natural, 1-0.13*pair-0.09*triple, 1.22, 0)
      LeftString -> (natural*(1-split), 0.135+0.14*pair, 0.49, 0.17*cos n)
      RightString -> (natural*(1+0.73*split), 0.083+0.15*triple, 0.58, -0.15*sin n)
      Sympathetic -> (natural*(1+0.0067*sin (1.50*n+0.3)), 0.13, 0.33, 0.17*n)
    f = hz*ratio
    angle = pi*hammerPoint key
    shape = if number < 7 then 1 else sin (angle*n)
    -- Hammer compliance and velocity set both spectral tilt and cutoff.
    tilt = 1+(hard-0.58)*1.52*unit ((n-1)*0.4)
    x = (f-hz)/contactBand key
    edge = case family of
      Direct -> hard*hard*0.059*sin (angle*n)*unit ((n-1)*0.4)/(1+0.036*n)
      _ -> 0
    transfer = 1 + unit ((n-1)*0.61)*(0.32*sin (0.024*f)+0.19*cos (0.101*f))
    initial = gain * (profile (octave key) number*shape*tilt+edge) * transfer * radiation f / (1+x*x)
    decay = speed * (0.273 + hz*0.00205 + f*0.00042 + 0.18*(n-1)
                   + 0.00000009*f*f) * (1+0.25*sin (0.017*f))
    phase = shift + (0.16+0.07*high)*sin (0.031*f) + 0.13*sin (0.134*f)
          + 0.047*variation key + 0.015*n*sin (0.011*f)

initialize :: Ptr Word8 -> Frame -> Frame -> Double -> Double -> Double -> Double -> Double -> IO ()
initialize !mem !age !released !hz !velocity !tone !seed !lift = do
  let key = keyFor hz velocity tone seed
      seconds = fromIntegral age/rate
      add !family !count !start = do
        let walk !n !offset
              | n > count = pure offset
              | otherwise = do
                  let Mode ratio amplitude decay phase = stringMode key family n
                      step = ratio/rate
                  if hz*step >= 0.49
                    then pure offset
                    else do
                      let angle = 2*pi*(phase+seconds*ratio*hz)
                          omega = 2*pi*hz*step
                          level = amplitude*exp (-decay*seconds)*unit ((0.49-hz*step)*12.5)
                          retain = exp (-decay/rate)
                      writeD mem offset (level*sin angle)
                      writeD mem (offset+8) (level*cos angle)
                      writeD mem (offset+16) (retain*cos omega)
                      writeD mem (offset+24) (retain*sin omega)
                      writeD mem (pitchData offset) step
                      writeD mem (pitchData offset+8) retain
                      walk (n+1) (offset+modeSize)
        walk 1 start
      -- 38 direct + 6 left + 6 right + 6 sympathetic = 56 modes.
      directCount = min 38 (5+floor (7900/(110+hz)))
      damping = (19 + 21*hz/(hz+245)) * unit ((1550-hz)/420)
      closed = 1-lift
      distance = (hz-300)/(hz+300)
  c <- add Direct directCount firstMode
  l <- add LeftString 6 c
  r <- add RightString 6 l
  a <- add Sympathetic 6 r
  let putEnd offset value = pokeByteOff mem offset (fromIntegral value :: Int32)
  putEnd centreEnd c
  putEnd leftEnd l
  putEnd rightEnd r
  putEnd airEnd a
  writeD mem initialPitch hz
  writeD mem pedal lift
  writeD mem damper (exp (-fromIntegral released/rate*damping*closed*closed))
  writeD mem contact (if released > 0 then closed else 0)
  writeD mem loss (damping/rate)
  writeD mem width (0.69+0.12*register key)
  writeD mem position (0.21*distance)
  writeD mem fast (exp (-6*seconds))
  writeD mem strike (exp (-97*seconds))
  writeD mem strength ((0.168 + 0.057*velocity)*(1-0.13*distance)*(1+0.033*seed))
{-# NOINLINE initialize #-}

-- The common loop rotates each complex mode by its constant damped step.
-- A moving pitch takes a second path with the same phase and damping state.
-- The oscillator keeps turning even when it crosses the anti-alias guard.
group :: Ptr Double -> Ptr Word8 -> Double -> Bool -> Int -> Int -> IO Double
group table mem hz moving start stop = if moving then walk True start 0 else walk False start 0
  where
    walk !bend !offset !total
      | offset >= stop = pure total
      | otherwise = do
          x <- readD mem offset
          y <- readD mem (offset+8)
          let rotate !c !s !level = do
                writeD mem offset (c*x+s*y)
                writeD mem (offset+8) (c*y-s*x)
                walk bend (offset+modeSize) (total+level*x)
          if bend
            then do
              step <- readD mem (pitchData offset)
              retain <- readD mem (pitchData offset+8)
              let increment = min 0.49 (hz*step)
              s <- sineUnit table increment
              c <- sineUnit table (advancePhase increment 0.25)
              rotate (retain*c) (retain*s) (unit ((0.49-increment)*12.5))
            else do
              c <- readD mem (offset+16)
              s <- readD mem (offset+24)
              rotate c s 1
{-# INLINE group #-}

-- Short, common resonances for the wooden case, key impact and bridge.
-- The tuning and radius are constants. These are damped impulse responses,
-- not oscillators kept alive by the note gate.
ring :: Ptr Word8 -> Int -> Double -> Double -> Double -> IO Double
ring mem offset hz decay input = do
  x <- readD mem offset
  y <- readD mem (offset+8)
  let angle = 2*pi*hz/rate
      r = exp (-decay/rate)
      next = (2*r*cos angle)*x-r*r*y + input*sin angle
  writeD mem (offset+8) x
  writeD mem offset (if abs next < 1e-18 then 0 else next)
  pure next
{-# INLINE ring #-}

-- Return through note-local scratch to keep the stereo pair out of the heap.
pianoSample :: Ptr Double -> Ptr Word8 -> Ptr Word8 -> Frame -> Frame
            -> Double -> Double -> Double -> IO (Double,Double)
pianoSample table state voice age released hz tone noise = do
  let mem = plusPtr voice voiceSynth
  play table state voice age released hz tone noise
  (,) <$> readD mem outL <*> readD mem outR
{-# INLINE pianoSample #-}

play :: Ptr Double -> Ptr Word8 -> Ptr Word8 -> Frame -> Frame
     -> Double -> Double -> Double -> IO ()
play !table !state !voice !age !released !hz !tone !noise = do
  let mem = plusPtr voice voiceSynth
      end offset = fromIntegral <$> (peekByteOff mem offset :: IO Int32)
  lift <- readD state pedalTarget
  began <- peekByteOff mem centreEnd :: IO Int32
  velocity <- readD voice voiceVelocity
  when (began == 0) (initialize mem age released hz velocity tone noise lift)
  remaining <- readD mem damper
  if remaining < 1e-8
    then writeD mem outL 0 >> writeD mem outR 0
    else do
      centreAt <- end centreEnd
      leftAt <- end leftEnd
      rightAt <- end rightEnd
      airAt <- end airEnd
      original <- readD mem initialPitch
      let moving = original /= hz
      direct <- group table mem hz moving firstMode centreAt
      left <- group table mem hz moving centreAt leftAt
      right <- group table mem hz moving leftAt rightAt
      sympathetic <- group table mem hz moving rightAt airAt
      previous <- readD mem pedal
      touching <- readD mem contact
      decay <- readD mem loss
      gain <- readD mem strength
      spread <- readD mem width
      pan <- readD mem position
      prompt <- readD mem fast
      hammer <- readD mem strike
      grain <- readD mem dust
      cushion <- readD mem felt
      let current = previous+0.003*(lift-previous)
          closed = if released > 0 then 1-current else 0
          touch = touching + 0.009*(closed-touching)
          energy = remaining*(1-decay*touch*touch)
          knock = max 0 (touch-touching)
          hard = 0.72*velocity + 0.28*tone
          fleck = grain+0.43*(noise-grain)
          wool = cushion+0.085*(fleck-cushion)
          impulse = if age == 0 then 1 else 0
          attack = max 0 (1-fromIntegral age/136)
          hit = 0.75*impulse + hammer*(0.06+0.075*hard)*noise
          release = knock*1.6
      writeD mem pedal current
      writeD mem contact touch
      writeD mem damper energy
      writeD mem dust fleck
      writeD mem felt wool
      writeD mem fast (if prompt < 1e-13 then 0 else prompt*exp (-6/rate))
      writeD mem strike (if hammer < 1e-13 then 0 else hammer*exp (-97/rate))
      low <- ring mem bodyLow 109 26 (hit+release)
      high <- ring mem bodyHigh 287 42 (hit-release)
      zing <- ring mem bridge 1657 98 (hit+release)
      tap <- ring mem treble 3203 235 hit
      board <- ring mem crown 183 25 (hit+release)
      edge <- ring mem rim 472 66 (hit+release)
      spine <- ring mem ribs 906 78 (hit+release)
      metal <- ring mem plate 2287 118 hit
      let body = 0.131*low + 0.077*high + (0.031+0.051*hard)*zing + 0.065*hard*tap
               + 0.085*board + 0.059*edge + 0.042*spine + 0.05*hard*metal
          action = hammer*(0.38*wool + (0.09+0.21*hard)*(fleck-wool))
                 + attack*(0.63+1.1*hard)*(fleck-wool)
          -- The felt and case are heard first. String motion arrives over
          -- several milliseconds as the hammer leaves the string.
          swell = 1-hammer
          leftSound = left*swell*swell
          rightSound = right*swell*swell*swell
          strings = direct*(0.46+0.54*prompt)*(1-hammer*hammer)
                  + (leftSound+rightSound)*(0.96-0.25*prompt)
          bloom = (0.19+current*0.81)*(1-prompt)*sympathetic
          centre = strings + bloom + action + body
          side = spread*(leftSound-rightSound) + pan*centre + 0.63*bloom + 0.023*(board-edge)
          level = gain*energy
      writeD mem outL (level*(centre-side))
      writeD mem outR (level*(centre+side))
{-# NOINLINE play #-}
