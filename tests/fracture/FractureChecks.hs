{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module FractureChecks (fractureChecks) where

import Aya.Audio
import qualified Aya.Project as Project
import Control.Monad (forM_, unless)
import Data.Aeson (eitherDecode, encode)
import qualified Data.ByteString as Bytes
import Data.IORef (modifyIORef', newIORef, readIORef)
import qualified Data.Vector.Storable as V
import System.FilePath ((</>))

type Signal = V.Vector Double

check :: String -> Bool -> IO ()
check what passed = unless passed (fail ("Fracture: " ++ what))

patch :: AudioPatch
patch = defaultPatch
  { patchAttack=0.001, patchRelease=0.044, patchTone=0.85, patchCutoff=13000
  , patchResonance=0.32, patchDelaySend=0, patchWobbleRate=2
  , patchSynth=defaultSynthPatch
    { synthOscA=Oscillator Saw 1 0.8, synthOscB=Oscillator Pulse 2 0.65
    , synthModRatio=3, synthPmIndex=1.6, synthPmDepth=3, synthOscBPm=(-0.52)
    , synthFold=2, synthDrive=4, synthBias=(-0.12), synthRingMix=0.15
    , synthFormant=0.85, synthVowel=0.06, synthVowelDepth=0.82, synthMotionSkew=0.21
    , synthSubLevel=0.78, synthSubRatio=1
    }
  }

example :: Double -> Double -> AudioPatch -> [Automation] -> AudioPlan
example hz pan sound lanes = AudioPlan 120 108000 1 Nothing
  [AudioTrack "bass" Fracture 1 pan False sound Nothing lanes]
  [AudioNote "note" "bass" 0 100800 hz 1] []

-- Test the unclipped samples. Looking only at exported PCM could conceal a
-- limiter in the master path, especially at extreme resonance and pan.
capture :: AudioPlan -> Frame -> Frame -> IO Signal
capture plan start end = do
  blocks <- newIORef []
  result <- streamAudio plan start end [RawMaster] $ \_ outputs -> case outputs of
    [(RawMaster,v)] -> modifyIORef' blocks (v:)
    _ -> fail "Missing Fracture master tap"
  either (fail . show) pure result
  samples <- V.map realToFrac . V.concat . reverse <$> readIORef blocks
  check "all frames present" (V.length samples == 2*fromIntegral (end-start))
  check "single voice stays within its peak budget" (V.all (\x -> abs x <= 0.990001) samples)
  pure samples

channel :: (Double -> Double -> Double) -> Signal -> Signal
channel f v = V.generate (V.length v `div` 2) $ \i -> 0.5*f (v V.! (2*i)) (v V.! (2*i+1))

rms :: Signal -> Double
rms v = sqrt (V.foldl' (\s x -> s+x*x) 0 v/fromIntegral (V.length v))

-- Measure a single Fourier component over a whole number of periods,
-- independently of the renderer's lookup tables and phase accumulators.
amplitude :: Double -> Signal -> Double
amplitude hz v =
  let angle = 2*pi*hz/fromIntegral sampleRate
      add (!a,!b) i x = (a+x*cos (angle*fromIntegral i), b+x*sin (angle*fromIntegral i))
      (real,imag) = V.ifoldl' add (0,0) v
  in 2*sqrt (real*real+imag*imag)/fromIntegral (V.length v)

fractureChecks :: FilePath -> IO ()
fractureChecks scratch = do
  check "score and audio tags agree"
    (eitherDecode "\"fracture\"" == Right Project.Fracture && encode Project.Fracture == "\"fracture\""
      && Project.audioInstrument Project.Fracture == Fracture && instrumentFromName "fracture" == Just Fracture)
  check "synth control set"
    (all (\p -> supportsParameter Fracture p == supportsParameter Synth p) [minBound .. maxBound])
  let source = patchSynth patch
      noSub = source {synthSubLevel=0}
      noBody = source {synthOscA=Oscillator Saw 1 0, synthOscB=Oscillator Pulse 2 0}
      play sound = example 50 0 patch {patchSynth=sound} []
      sample sound = capture (play sound) 12000 60000
  whole <- capture (play source) 0 108000
  body <- sample noSub
  sub <- sample noBody
  muted <- sample noBody {synthSubLevel=0}
  let mid = channel (+) body
      side = channel (-) body
      bass = channel (+) sub
      held = V.slice 24000 96000 whole
  check "no attack leaks through muted oscillators" (V.all (==0) muted)
  check "sub is centred and follows pitch" (V.all (==0) (channel (-) sub)
    && abs (amplitude 50 bass - 0.34*0.78/sqrt 2) < 1e-5)
  check "body and sub add independently at unity gain"
    (V.all (\x -> abs x < 1e-6) (V.zipWith (-) held (V.zipWith (+) body sub)))
  octave <- capture (example 25 0 patch [Automation Bend [(0,12)]]) 12000 60000
  check "a twelve-semitone bend transposes both body and sub" (octave == held)
  check "room below the growl for a separate bass track" (amplitude 50 mid < 0.02*rms mid)
  check "audible centre and high-frequency width" (rms mid > 0.065 && rms side > 0.1*rms mid
    && rms side < 0.5*rms mid && amplitude 50 side < 0.002*rms mid)
  -- At 120 BPM two sweeps per quarter give four different articulations
  -- per second. At 50 Hz every oscillator also completes an integer cycle.
  let spanAt offset = V.slice (2*offset) 19200 whole
      distance a b = rms (V.zipWith (-) a b)
  check "four sweeps return to the same phase"
    (distance (spanAt 24000) (spanAt 72000) < 1e-6)
  check "different articulation two sweeps later"
    (distance (spanAt 24000) (spanAt 48000) > 0.01)
  check "release finishes" (V.all (==0) (V.drop (2*103000) whole))
  forM_ [(WobbleRate,3.3),(PmIndex,0.1),(Fold,6),(Drive,0.5),(Vowel,0.86),(Cutoff,850)] $ \(lane,value) -> do
    changed <- capture (example 50 0 patch [Automation lane [(0,value)]]) 12000 24000
    check ("responds to " ++ show lane) (distance changed (V.take 24000 held) > 0.002)
  -- Half the tempo or halve the rate on the same 32-frame control tick.
  -- Both preserve the first sweep and slow the rest of the sustained note.
  let slower = (play source) {planTempoEvents=[(12000,60)]}
      rateLane = Automation WobbleRate [(0,2),(11999,2),(12000,1)]
  tempoChange <- capture slower 0 48000
  rateChange <- capture (example 50 0 patch [rateLane]) 0 48000
  check "tempo and rate scale the same motion clock" (tempoChange == rateChange &&
    V.take 24000 tempoChange == V.take 24000 whole &&
    distance tempoChange (V.take 96000 whole) > 0.01)
  let loud = source {synthDrive=12,synthFold=8,synthBias=1,synthPmIndex=8,synthSubLevel=1}
      extreme = patch {patchTone=1,patchCutoff=20000,patchResonance=0.95,patchSynth=loud}
  forM_ [-1,1] $ \pan -> do
    hard <- capture (example 37.625 pan extreme []) 0 48000
    check "strong off-centre signal" (rms hard > 0.09)
  let high = loud {synthOscA=Oscillator Pulse 1 1,synthOscB=Oscillator Sine 1 0,
                   synthFormant=0,synthSubLevel=0,synthRingMix=0}
  top <- channel (+) <$> capture (example 17500 0 extreme {patchSynth=high} []) 12000 60000
  let carrier = amplitude 17500 top
  -- The fifth and sixth harmonics would fold to 8.5 and 9 kHz.
  check "high-register alias probes" (carrier > 0.05 &&
    all (\f -> amplitude f top < 0.0001*carrier) [8500,9000])
  let path = scratch </> "fracture.wav"
  report <- renderWav path (play source) Nothing >>= either (fail . show) pure
  pcm <- Bytes.readFile path >>= either (fail . show) pure . decodeWave
  check "24-bit export agrees with the raw tap" (renderClippedSamples report == 0 &&
    pcmFrames pcm >= 108000 && pcmChannels pcm == 2 && pcmSampleRate pcm == 48000 &&
    V.and (V.zipWith (\x y -> abs (realToFrac x-y) < 1e-6) (pcmSamples pcm) whole))
  putStrLn "Fracture checks passed (independent sub, phase, stereo, automation, peak, alias probes and export)."
