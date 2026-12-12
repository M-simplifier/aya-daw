{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Aya.Audio
import Aya.Compile (compileProject)
import Aya.EnginePlan (toAudioPlan)
import qualified Aya.Project as Project
import Control.Monad (forM_, unless)
import Data.Aeson (eitherDecode, encode)
import Data.Either (isLeft)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Ratio ((%))
import qualified Data.Vector.Storable as V

main :: IO ()
main = do
  projectChecks
  let pitched = [Bass,Pad,Bell,Lead,Pluck,Wobble,Synth,Choir,Bowed,Glass,Piano,Fracture]
      drumsAndSample = [Kick,Snare,Hat,Sample]
  check "Bend is available on pitched instruments" $
    all (flip supportsParameter Bend) pitched && not (any (flip supportsParameter Bend) drumsAndSample)
  forM_ pitched checkInstrument
  sweepChecks
  putStrLn "Bend checks passed (project round trip, bounds, all pitched instruments, interpolation and checkpoints)."

check :: String -> Bool -> IO ()
check label passed = unless passed (fail ("Pitch bend: " ++ label))

accepted :: Show e => Either e a -> IO a
accepted = either (fail . show) pure

projectChecks :: IO ()
projectChecks = do
  check "tag and unit agree with the audio engine" $
    eitherDecode "\"bend\"" == Right Project.Bend && encode Project.Bend == "\"bend\"" &&
    Project.audioParameter Project.Bend == Bend && parameterRange Bend == (-12,12)
  let source = Project.emptyProject
      fixture points = source { Project.projectTempo=120, Project.projectTracks=
        [(Project.defaultTrack (Project.Id "line") "Line" Project.Lead)
         {Project.trackAutomation=[Project.Automation Project.Bend points]}] }
      project = fixture [Project.Point 0 0, Project.Point (Project.beat (1%3)) (-1.5), Project.Point 1 12]
      compile input = compileProject input >>= toAudioPlan
  decoded <- accepted (eitherDecode (encode project))
  check "an editable project round trips" (decoded == project)
  plan <- accepted (compile decoded)
  check "beat points survive conversion to exact frames" $
    map trackAutomation (planTracks plan) == [[Automation Bend [(0,0),(8000,-1.5),(24000,12)]]]
  check "project rejects an out-of-range value" (isLeft (compile (fixture [Project.Point 0 12.001])))
  check "subsample points are rejected" $
    isLeft (compile (fixture [Project.Point 0 0, Project.Point (Project.beat (1%1000000)) 1]))
  forM_ [(-12.001),12.001,0/0,1/0] $ \value ->
    check "audio plan rejects an invalid bend" $
      isLeft (validateAudioPlan (song Lead 440 [Automation Bend [(0,value)]]))
  check "audio plan rejects bends for drums" $
    isLeft (validateAudioPlan (song Kick 440 [Automation Bend [(0,1)]]))

song :: Instrument -> Double -> [Automation] -> AudioPlan
song kind hz lanes =
  AudioPlan 120 42000 0.4 Nothing [AudioTrack "line" kind 0.68 0 False patch Nothing lanes]
    [AudioNote "held" "line" 0 39500 hz 0.7] []
  where patch = defaultPatch {patchDelaySend=0,patchAttack=0.004,patchRelease=0.025}

type Stereo = V.Vector Float

capture :: IORef [Stereo] -> [(RenderTarget,Stereo)] -> IO ()
capture ref [(Master,samples)] = modifyIORef' ref (samples:)
capture _ _ = fail "Unexpected channel list from the stream"

render :: AudioPlan -> [(Frame,Frame)] -> IO Stereo
render plan windows = do
  ref <- newIORef []
  _ <- streamWindows plan windows [Master] (\_ _ -> capture ref) >>= accepted
  V.concat . reverse <$> readIORef ref

checkInstrument :: Instrument -> IO ()
checkInstrument kind = do
  let takeAudio value = render value [(0,4800)]
      baseHz = 220.375
      plan = song kind baseHz
      expect label = check (show kind ++ " " ++ label)
  base <- takeAudio (plan [])
  explicitZero <- takeAudio (plan [Automation Bend [(0,0),(41999,0)]])
  expect "explicit zero is sample-identical to no lane" (explicitZero == base && V.any (/= 0) base)
  octave <- takeAudio (plan [Automation Bend [(0,12)]])
  doubled <- takeAudio (song kind (2*baseHz) [])
  expect "one octave up equals a note at twice the frequency" (octave == doubled && octave /= base)
  highest <- takeAudio (song kind 20000 [Automation Bend [(0,12)]])
  lowest <- takeAudio (song kind 8 [Automation Bend [(0,-12)]])
  expect "admitted pitch extremes stay finite" $
    all (V.all (\sample -> not (isNaN sample || isInfinite sample))) [highest,lowest]

sweepChecks :: IO ()
sweepChecks = do
  let root = 220.375
      bend = Automation Bend [(5303,0),(15187,12),(23011,12),(28411,-12),(35011,-12)]
      basis = song Synth root [bend]
      sinePatch = defaultSynthPatch
        { synthOscA=Oscillator Sine 1 1, synthOscB=Oscillator Sine 1 0
        , synthPmIndex=0, synthPmDepth=0, synthFold=0, synthDrive=0
        , synthSubLevel=0, synthFormant=0 }
      pureCarrier track = track {trackPatch=(trackPatch track) {patchSynth=sinePatch}}
      plan = basis {planTracks=map pureCarrier (planTracks basis), planTempoEvents=[(10003,93),(27911,147)]}
      edges = [0,1,31,32,33,5302,5303,5304,10003,15186,15187,15188,27911,39531,42000]
  whole <- render plan [(0,42000)]
  segmented <- render plan (zip edges (drop 1 edges))
  check "the audio does not depend on block splits around points" (whole == segmented)
  flat <- render (plan {planTracks=map (\t -> t {trackAutomation=[]}) (planTracks plan)}) [(0,5304)]
  check "audio before the first ramp is sample-identical" (V.take (V.length flat) whole == flat)
  check "middle of the ramp is between the expected pitch endpoints" (measuredBetween 9000 13000 (310,345) whole)
  check "positive and negative plateaus reach the octave frequencies" $
    measuredBetween 15600 22400 (430,450) whole && measuredBetween 29600 38200 (105,116) whole
  index <- buildSeekIndex plan [5303,10003,15187,28411] >>= accepted
  ref <- newIORef []
  let windows = [(28411,28507),(5302,5305),(15187,15208),(10000,10007)]
  _ <- streamIndexed index windows [Master] (\_ _ -> capture ref) >>= accepted
  indexed <- V.concat . reverse <$> readIORef ref
  let extract (start,end) = V.slice (2*fromIntegral start) (2*fromIntegral (end-start)) whole
  check "a resumed checkpoint agrees exactly with the continuous bounce" (indexed == V.concat (map extract windows))

-- A sine carrier has one rising zero crossing per fundamental cycle.
measuredBetween :: Int -> Int -> (Double,Double) -> Stereo -> Bool
measuredBetween start end (lo,hi) samples = lo <= measured && measured <= hi
  where
    crossings !index !count
      | index >= end = count
      | otherwise =
          let rising = samples V.! (2*(index-1)) <= 0 && samples V.! (2*index) > 0
          in crossings (index+1) (if rising then count+1 else count)
    measured = fromIntegral (crossings (start+1) (0 :: Int) * sampleRate) / fromIntegral (end-start)
