{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Aya.Audio
import qualified Aya.Project as Project
import Control.Monad (forM_, unless)
import Data.Aeson (eitherDecode, encode)
import qualified Data.ByteString as Bytes
import Data.Either (isLeft)
import Data.Text (Text)
import qualified Data.Vector.Storable as V
import FractureChecks (fractureChecks)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

type Signal = V.Vector Double

check :: String -> Bool -> IO ()
check name passed = unless passed (fail ("Voice regression: " ++ name))

main :: IO ()
main = withSystemTempDirectory "aya-voices" $ \scratch -> do
  let render = auditionFile (scratch </> "voice.wav")
  forM_ [(Project.Choir,Choir,"choir"), (Project.Bowed,Bowed,"bowed"), (Project.Glass,Glass,"glass")] $
    \(editor,engine,tag) -> do
      check "score and audio tags agree"
        (eitherDecode (encode (tag :: Text)) == Right editor && encode editor == encode tag
         && Project.audioInstrument editor == engine && instrumentName engine == tag
         && instrumentFromName tag == Just engine)
      performanceChecks render engine
  check "expression is one lane in the project and the renderer"
    (eitherDecode "\"expression\"" == Right Project.Expression &&
     encode Project.Expression == "\"expression\"" && Project.audioParameter Project.Expression == Expression)
  check "the legacy synth keeps all of its original lanes"
    (filter (supportsParameter Synth) [minBound .. maxBound] == [Gain,Pan,Cutoff,WobbleRate,PmIndex,Fold,Drive,Vowel,Bend])
  check "the legacy ordinals are unchanged"
    (map fromEnum [Bass,Pad,Bell,Lead,Pluck,Kick,Snare,Hat,Sample,Wobble,Synth,Choir,Bowed,Glass] == [0..13])
  forM_ [(Pad,Expression), (Bowed,Vowel), (Glass,Vowel), (Choir,Fold), (Choir,Drive)] $ \(kind,parameter) ->
    check "reject a lane belonging to another instrument"
      (isLeft (validateAudioPlan (fixture kind 0.5 [constant parameter 0.5])))
  vowelChecks render
  pianoChecks render
  fractureChecks scratch
  putStrLn "Voice checks passed (tags, control scope, WAV, pitch, vowels, bow contact, hammer, pedal, bass and release)."

type Audition = AudioPlan -> IO (Signal,Signal)

-- Use the public 24-bit file route so a render that never reaches the
-- consumer, or an accidental mono conversion, cannot pass the spectral tests.
auditionFile :: FilePath -> Audition
auditionFile path plan = do
  report <- renderWav path plan Nothing >>= either (fail . show) pure
  check "no clipped samples" (renderClippedSamples report == 0 && renderPeak report < 1)
  pcm <- Bytes.readFile path >>= either (fail . show) pure . decodeWave
  check "48 kHz stereo" (pcmSampleRate pcm == 48000 && pcmChannels pcm == 2 && pcmFrames pcm >= 66000)
  let channel offset = V.generate (pcmFrames pcm) $ \index ->
        realToFrac (pcmSamples pcm V.! (2*index + offset))
  pure (channel 0,channel 1)

constant :: Parameter -> Double -> Automation
constant lane value = Automation lane [(0,value)]

fixture :: Instrument -> Double -> [Automation] -> AudioPlan
fixture kind mouth lanes = AudioPlan 120 66000 1 Nothing
  [AudioTrack "ensemble" kind 0.85 0 False patch Nothing lanes]
  [AudioNote "tenor" "ensemble" 0 52800 220.375 0.82] []
  where
    patch = defaultPatch {patchDelaySend=0,patchAttack=0.012,patchRelease=0.18,patchTone=0.59,
                          patchSynth=defaultSynthPatch {synthVowel=mouth}}

power :: Signal -> Double
power signal = V.foldl' (\acc x -> acc+x*x) 0 signal / fromIntegral (V.length signal)

mid :: (Signal,Signal) -> Signal
mid = uncurry (V.zipWith (\l r -> 0.5*(l+r)))

-- A bank of short Goertzel observations tolerates the intentional pitch
-- spread of a section. Frequencies and time windows are in Hz and frames.
atHz :: Double -> Signal -> Double
atHz hz samples = sum [energy (V.slice offset width samples) | offset <- [0,width .. V.length samples-width]]
  where
    width = 960
    coeff = 2*cos (2*pi*hz/48000)
    energy block =
      let advance (!a,!b) x = (x+coeff*a-b,a)
          (p,q) = V.foldl' advance (0,0) block
      in p*p+q*q-coeff*p*q

performanceChecks :: Audition -> Instrument -> IO ()
performanceChecks render kind = do
  let expect test = check (show kind ++ " " ++ test)
      dry = fixture kind 0.5
      held = V.slice 12480 23040 . mid
  expect "admit expression" (supportsParameter kind Expression && parameterRange Expression == (0,1))
  forM_ [(-0.001),1.01,0/0] $ \value ->
    expect "reject expression outside its domain" (isLeft (validateAudioPlan (dry [constant Expression value])))
  silence <- render (dry [constant Expression 0])
  expect "no excitation at zero" (all (V.all (==0)) [fst silence,snd silence])
  tone@(left,right) <- render (dry [])
  matching <- render (dry [constant Expression 0.6])
  expect "default pressure reproduces the same stereo take" (tone == matching)
  let body = held tone
      active = power body
  expect "section projects in mono" (active > 0.00003)
  expect "spatial movement survives export" (power (V.zipWith (-) left right) > 0.0001*active)
  expect "fractional fundamental dominates the detuned control"
    (atHz 220.375 body > 3*atHz 295 body)
  let original = dry []
      rounded = original {planNotes=map (\n -> n {noteFrequency=220}) (planNotes original)}
  snapped <- held <$> render rounded
  expect "a sub-Hz edit actually moves phase"
    (power (V.zipWith (-) snapped body) > 0.01*active)
  expect "finite release" (power (V.slice 53000 2400 left) > 0 && V.all (==0) (V.drop 62000 left))
  extremes <- mid <$> render (original {planNotes=
    [AudioNote "bottom" "ensemble" 0 19200 8 0.55,
     AudioNote "top" "ensemble" 30000 19200 20000 0.55]})
  expect "the admitted pitch limits render cleanly"
    (all (\offset -> power (V.slice offset 9600 extremes) > 0) [4800,34800])
  swell <- render (dry [Automation Expression [(0,0.13),(19000,0.13),(27000,1),(52800,1)]])
  let phrase = mid swell
      piano = V.slice 6200 11520 phrase
      forte = V.slice 35000 11520 phrase
  expect "crescendo under a held gate" (power forte > 4*power piano)
  case kind of
    Glass -> do
      let strike = V.slice 1440 5760 (mid tone)
          ring = V.slice 21120 5760 (mid tone)
      expect "free glass mode decays while the played pitch rings"
        (atHz (2.43*220.375) strike > 5*atHz (2.43*220.375) ring &&
         atHz 220.375 ring > 10*atHz (2.43*220.375) ring)
    Bowed -> do
      let highFraction signal = power (V.zipWith (-) (V.drop 1 signal) signal) / power signal
      putStrLn ("Bowed gain-matched difference power (p, f) = " ++ show (highFraction piano,highFraction forte))
      expect "pressure changes the spectrum, even after gain matching"
        (highFraction forte > 1.35*highFraction piano)
    _ -> pure ()

vowelChecks :: Audition -> IO ()
vowelChecks render = do
  let section = V.slice 14400 28800 . mid
      relativeFront xs = atHz 2203.75 xs / atHz 881.5 xs
  closed <- render (fixture Choir 0 [])
  front <- render (fixture Choir 1 [])
  lane <- render (fixture Choir 0 [constant Vowel 1])
  check "vowel automation overrides the mouth setting" (lane == front)
  check "I emphasizes the upper cluster relative to U"
    (relativeFront (section front) > 5*relativeFront (section closed))
  let slide = Automation Vowel [(0,0),(19000,0),(29000,1),(52800,1)]
  vowelChange <- mid <$> render (fixture Choir 0 [slide])
  check "mouth moves without a new note"
    (relativeFront (V.slice 33600 14400 vowelChange) > 3*relativeFront (V.slice 4800 14400 vowelChange))

pianoChecks :: Audition -> IO ()
pianoChecks render = do
  check "piano and pedal survive score conversion"
    (eitherDecode "\"piano\"" == Right Project.Piano && encode Project.Piano == "\"piano\""
      && Project.audioInstrument Project.Piano == Piano && instrumentFromName "piano" == Just Piano
      && eitherDecode "\"pedal\"" == Right Project.Pedal && encode Project.Pedal == "\"pedal\""
      && Project.audioParameter Project.Pedal == Pedal)
  check "pedal belongs to piano" (filter (\i -> supportsParameter i Pedal) [minBound..maxBound] == [Piano]
    && parameterRange Pedal == (0,1) && not (supportsParameter Piano Expression))
  let key hz velocity lanes = AudioPlan 120 66000 1 Nothing
        [AudioTrack "keys" Piano 0.7 0 False patch Nothing lanes]
        [AudioNote "touch" "keys" 0 9600 hz velocity] []
      patch = defaultPatch {patchAttack=0.001,patchRelease=1.8,patchDelaySend=0,
        patchTone=0.54,patchCutoff=15500,patchResonance=0.05}
      play velocity lanes = render (key 220.375 velocity lanes)
      strike = V.slice 320 7200 . mid
      edge x = power (V.zipWith (-) x (V.drop 1 x)) / power x
      tailPower = power . V.slice 29120 7680 . mid
  forM_ [1.01,-0.01,0/0] $ \bad ->
    check "reject invalid damper travel" (isLeft (validateAudioPlan (key 220 0.6 [constant Pedal bad])))
  weak <- strike <$> play 0.26 []
  strong <- strike <$> play 0.92 []
  check "a harder strike changes the normalized spectrum and the level"
    (edge strong > 1.4*edge weak && power strong > 10*power weak)
  bass <- strike <$> render (key 55 0.74 [])
  treble <- strike <$> render (key 784 0.74 [])
  check "the third partial leads in the bass while the treble carries the fundamental"
    (atHz 165 bass > 1.5*atHz 55 bass && atHz 784 treble > 8*atHz 2352 treble)
  closed <- play 0.68 []
  shut <- play 0.68 [constant Pedal 0]
  half <- play 0.68 [constant Pedal 0.5]
  open@(l,r) <- play 0.68 [constant Pedal 1]
  check "pedal starts up" (closed == shut)
  check "partial damping lies strictly between full damping and open strings"
    (tailPower open > 8*tailPower half && tailPower half > 8*tailPower closed)
  check "sound survives in mono with a spatially distinct aftersound"
    (tailPower open > 1e-5 && power (V.zipWith (-) l r) > 1e-3*power (mid open))
  let early = V.slice 9200 9600 (mid open)
  check "score pitch is present after the hammer and key are gone" (atHz 220.375 early > 4*atHz 315 early)
  bent <- play 0.68 [constant Pedal 1,Automation Bend [(0,0),(9200,0),(15100,7)]]
  let later = V.slice 18240 9600 (mid bent)
  check "a pedal-held note follows a pitch change after note-off"
    (atHz 330.2 later > 4*atHz 220.375 later)
  caught <- play 0.68 [Automation Pedal [(0,1),(14500,1),(15000,0),(18100,0),(18600,1)]]
  missed <- play 0.68 [Automation Pedal [(0,0),(25700,0),(26200,1)]]
  check "re-pedalling can save a partial decay but cannot revive a muted key"
    (tailPower open > 4*tailPower caught && tailPower caught > 100*tailPower missed)
  forM_ [8,27.5,55,4186,20000] $ \hz -> do
    x <- strike <$> render (key hz 0.92 [])
    check "all registers, including the admitted extremes, render" (power x > 1e-8)
  putStrLn ("Piano normalized difference power (p, f) = " ++ show (edge weak,edge strong))
