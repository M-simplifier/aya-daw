{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Aya.Audio.Mix.Runtime
import Aya.Mix
import Control.Exception (bracket)
import Control.Monad (forM_, replicateM, replicateM_, unless, void, when)
import Data.Aeson (eitherDecode, encode)
import Data.Aeson.Types (parseEither)
import Data.ByteString.Lazy (ByteString)
import Data.Either (isLeft)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Word (Word8)
import Foreign (Ptr, free, mallocBytes, peekByteOff, pokeByteOff, plusPtr)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Conc (getAllocationCounter)

assert :: String -> Bool -> IO ()
assert label ok = unless ok (fail label)

near :: String -> Double -> Double -> IO ()
near label want got = assert (label ++ ": expected " ++ show want ++ ", got " ++ show got)
  (abs (want-got) <= 1e-8)

stereo :: String -> (Double,Double) -> (Double,Double) -> IO ()
stereo label (l,r) (x,y) = near (label ++ " L") l x >> near (label ++ " R") r y

type Plan = Ptr Word8

-- Every consumer test goes through the real graph, flat serializer, bounds
-- check and publication path. Guard words cover the maximal-size graph too.
withPlan :: [(Text,Bool)] -> Mixer -> (Plan -> IO a) -> IO a
withPlan tracks mixer use = do
  graph <- either (fail . T.unpack) pure (compileMixer tracks mixer)
  bracket (mallocBytes (mixPlanBytes+16)) free $ \base -> do
    let p = base `plusPtr` 8
        sentinel = 9273625 :: Int
    pokeByteOff base 0 sentinel
    pokeByteOff base (mixPlanBytes+8) sentinel
    writeMixPlan p graph
    checkMixPlan p (length tracks) >>= assert "valid flat mixer"
    checkMixPlan p (length tracks+1) >>= assert "reject mismatched track count" . not
    mixEnabled p >>= assert "legacy bypass" . (== (mixer /= defaultMixer))
    mixBusCount p >>= assert "flat bus count" . (== length (mixBuses mixer))
    value <- use p
    a <- peekByteOff base 0
    b <- peekByteOff base (mixPlanBytes+8)
    assert "flat mixer stayed within its slot" (a == sentinel && b == sentinel)
    pure value

installFresh :: MixRuntime -> Plan -> IO ()
installFresh rt p = void (installMix rt p) >> resetMix rt

source :: [(Text,Bool)]
source = [("src",False)]

fx :: Processor -> Insert
fx = Insert Nothing False

single :: Processor -> Mixer
single processor = defaultMixer {mixMaster = [fx processor]}

canonical :: ByteString -> Either String Mixer
canonical bytes = eitherDecode bytes >>= parseEither parseMixer

codecTests :: IO ()
codecTests = do
  let allTypes = "{\"tracks\":[{\"id\":\"src\",\"sends\":[{\"to\":\"room\"}],\"inserts\":[\
        \{\"type\":\"highpass\"},{\"type\":\"lowpass\"},{\"type\":\"eq\"},{\"type\":\"lowShelf\"},\
        \{\"type\":\"highShelf\"},{\"type\":\"compressor\"},{\"type\":\"dynamicEq\"}]}],\
        \\"buses\":[{\"id\":\"room\",\"inserts\":[{\"type\":\"reverb\",\"id\":\"hall\",\"mix\":1},\
        \{\"type\":\"delay\",\"bypass\":true}]}],\"master\":[{\"type\":\"saturator\"},{\"type\":\"limiter\"}]}"
  mixer <- either fail pure (canonical allTypes)
  assert "all processors roundtrip" (canonical (encode (mixerJSON mixer)) == Right mixer)
  withPlan source mixer (const (pure ()))
  assert "empty optional mixer" (canonical "{}" == Right defaultMixer)
  forM_ [ "{\"bus\":[]}", "{\"tracks\":null}", "{\"tracks\":[{\"id\":\"a\",\"gain\":null}]}"
        , "{\"master\":[{\"type\":\"charger\"}]}", "{\"master\":[{\"type\":\"eq\",\"gain\":2}]}"
        , "{\"buses\":[{\"id\":\"hall\",\"sends\":[{}]}]}"
        , "{\"master\":[{\"type\":\"compressor\",\"key\":null}]}" ] $ \bad ->
    assert ("strict mixer input " ++ show bad) (isLeft (canonical bad))

graphTests :: IO ()
graphTests = do
  let a = defaultStrip "a"
      b = defaultStrip "b"
      t = defaultStrip "src"
      busList bs = defaultMixer {mixBuses=bs}
      key k = fx (Compressor (Detector (Just k) (-20) 2 20) (Compression 4 0 0 1))
      room = fx (Reverb (Room 1 1 0.5 0 1))
      named = Insert (Just "same") False (Limiter 0 60)
      bad label m = assert label (isLeft (compileMixer source m))
  bad "unknown override" (Mixer [a] [] [])
  bad "track and bus share an ID" (busList [t])
  bad "reserved master bus" (busList [defaultStrip "master"])
  bad "invalid bus ID" (busList [defaultStrip "one/two"])
  bad "unknown output" (busList [a {stripOutput="b"}])
  bad "unknown send destination" (busList [a {stripSends=[Send "b" 1 False]}])
  bad "missing key" (Mixer [] [] [key "missing"])
  bad "missing key while bypassed" (Mixer [] [] [(key "missing"){insertBypass=True}])
  bad "duplicate route" (busList [a {stripOutput="b",stripSends=[Send "b" 1 True]},b])
  bad "send and direct form feedback" (busList [a{stripOutput="b"},b{stripSends=[Send "a" 1 True]}])
  bad "signal and detector form feedback" (Mixer [t{stripOutput="a",stripInserts=[key "a"]}] [a] [])
  bad "self key cycle" (Mixer [t{stripInserts=[key "src"]}] [] [])
  bad "duplicate IDs inside one rack" (Mixer [] [] [named,named])
  bad "NaN" (single (Peak 400 (0/0) 1))
  bad "infinity" (single (Highpass (1/0) 1))
  bad "detector poles" (single (Limiter (-1) 0))
  bad "feedback bound" (single (Delay (Echo 100 1 0 0 1)))
  bad "too many spatial processors" (Mixer [] [] (replicate 9 room))
  bad "too many bypassed inserts" (Mixer [] [] (replicate 13 room{insertBypass=True}))
  bad "too many buses" (busList [defaultStrip (T.pack (show i)) | i <- [0..16::Int]])
  assert "track named master can feed the master" (not (isLeft (compileMixer [("master",False)] defaultMixer)))
  assert "track capacity" (isLeft (compileMixer [(T.pack (show i),False) | i <- [0..64::Int]] defaultMixer))
  let echo = fx (Delay (Echo 100 0 1 0 1))
      serial = Mixer [t {stripOutput="a",stripInserts=[echo]}]
                     [b{stripInserts=[echo]},a{stripOutput="b",stripInserts=[echo]}] [echo]
  plan <- either (fail . T.unpack) pure (compileMixer source serial)
  assert "stem order independent of bus scheduling" (busIds plan == ["b","a"] && busIndex plan "a" == Just 1)
  assert "tail accounts for serial paths" (mixerTailFrames plan >= 19200 && mixerTailFrames plan <= 22000)

routingTests :: MixRuntime -> IO ()
routingTests rt = do
  -- Independent scalar oracle. A direct dry route and a separate send return
  -- meet at the master. A zero fader leaves the pre-send alive, mute does not.
  forM_ [False,True] $ \pre -> forM_ [False,True] $ \muted ->
    forM_ [0,0.5,1.25] $ \gain -> forM_ [0,1,2] $ \width -> do
      let track = (defaultStrip "src"){stripOutput="dry",stripSends=[Send "aux" 0.5 pre]
                                      ,stripGain=gain,stripWidth=width,stripPan=0.75}
          dry = (defaultStrip "dry"){stripGain=0.5}
          aux = (defaultStrip "aux"){stripGain=0.25}
          graph = Mixer [track] [aux,dry] []
          scale k (l,r) = (k*l,k*r)
          add (l,r) (x,y) = (l+x,r+y)
          raw = if muted then (0,0) else (0.8,0.2)
          post = if muted then (0,0) else ((0.5+0.3*width)*gain*0.5,(0.5-0.3*width)*gain)
          expectedAux = scale 0.125 (if pre then raw else post)
      withPlan [("src",muted)] graph $ \p -> do
        installFresh rt p
        writeMixTrack rt 0 0.8 0.2
        finishMix rt p >>= stereo "dry + return" (add (scale 0.5 post) expectedAux)
        readMixTrack rt 0 >>= stereo "post insert track tap" post
        readMixBus rt 0 >>= stereo "aux stem" expectedAux
        readMixBus rt 1 >>= stereo "dry stem" (scale 0.5 post)
        finishMix rt p >>= stereo "omitted source does not repeat" (0,0)
  withPlan source defaultMixer $ \p -> do
    installFresh rt p
    writeMixTrack rt 0 0.7 (-0.3)
    finishMix rt p >>= stereo "neutral strip" (0.7,-0.3)
  let muted = (defaultStrip "src"){stripMute=True,stripSends=[Send "fx" 1 True]}
  withPlan source (Mixer [muted] [defaultStrip "fx"] []) $ \p -> do
    installFresh rt p
    writeMixTrack rt 0 1 1
    finishMix rt p >>= stereo "mute cuts even a pre-send" (0,0)

filterTests :: MixRuntime -> IO ()
filterTests rt = do
  let dB d = 10 ** (d/20)
      check label processor sign target = withPlan source (single processor) $ \p -> do
        installFresh rt p
        let run !n !v
              | n == (0::Int) = pure ()
              | otherwise = do
                  writeMixTrack rt 0 v (-v)
                  pair <- finishMix rt p
                  when (n == 1) (stereo label (target*v,-target*v) pair)
                  run (n-1) (sign*v)
        run 4096 0.2
  check "highpass removes DC" (Highpass 1200 0.707) 1 0
  check "lowpass retains DC" (Lowpass 1200 0.707) 1 1
  check "lowpass removes Nyquist" (Lowpass 1200 0.707) (-1) 0
  check "shelf at DC" (LowShelf 800 6) 1 (dB 6)
  check "shelf at Nyquist" (HighShelf 800 (-9)) (-1) (dB (-9))
  -- Center-frequency gain is part of the musical contract, measured on
  -- a whole number of steady-state cycles, not from the coefficient writer.
  let sineGain processor hz = withPlan source (single processor) $ \p -> do
        installFresh rt p
        let loop !n !energy
              | n >= (9600::Int) = pure (sqrt (energy / (2400*0.01)))
              | otherwise = do
                  let x = 0.1 * sin (2*pi*hz*fromIntegral n/48000)
                  writeMixTrack rt 0 x x
                  (out,_) <- finishMix rt p
                  loop (n+1) (if n >= 4800 then energy+out*out else energy)
        loop 0 0
  sineGain (Peak 1200 2 9) 1200 >>= near "peak center gain" (dB 9)
  let clip = single (Saturator 0 1)
  withPlan source clip $ \p -> do
    installFresh rt p
    writeMixTrack rt 0 1 (-1)
    finishMix rt p >>= stereo "ADAA first interval" (sqrt 2-1,1-sqrt 2)
    writeMixTrack rt 0 1 (-1)
    finishMix rt p >>= stereo "ADAA equal samples" (1/sqrt 2,-1/sqrt 2)
    writeMixTrack rt 0 (-1) 1
    finishMix rt p >>= stereo "ADAA symmetric interval" (0,0)

sidechainTests :: MixRuntime -> IO ()
sidechainTests rt = do
  let detector = Detector (Just "key") (-24) 0.1 5
      comp knee = Compressor detector (Compression 4 knee 0 1)
      keyed processor keyLevel hz = do
        let sourceStrip = (defaultStrip "bed"){stripInserts=[fx processor]}
        withPlan [("bed",False),("key",False)] (Mixer [sourceStrip] [] []) $ \p -> do
          installFresh rt p
          let loop !n !energy
                | n >= (9600::Int) = pure (sqrt (energy/(2400*0.04)))
                | otherwise = do
                    let x = 0.2 * cos (2*pi*hz*fromIntegral n/48000)
                    writeMixTrack rt 0 x x
                    writeMixTrack rt 1 0 keyLevel
                    void (finishMix rt p)
                    (out,_) <- readMixTrack rt 0
                    loop (n+1) (if n >= 4800 then energy+out*out else energy)
          loop 0 0
  keyed (comp 0) 1 1000 >>= near "linked 4:1 compression, 24dB over" (10 ** (-18/20))
  keyed (comp 8) (10 ** (-24/20)) 1000 >>= near "soft knee at threshold" (10 ** (-0.75/20))
  keyed (comp 6) 0 1000 >>= near "external key silence is unity" 1
  let dip = DynamicEq detector (Dip 1600 2 12)
  keyed dip 1 1600 >>= near "sidechain dip center" (10 ** (-12/20))
  keyed dip 0 1600 >>= near "silent key restores lead band" 1
  keyed dip 1 100 >>= assert "dip preserves bass" . (>0.99)
  withPlan source (single (Limiter (-6) 5)) $ \p -> do
    installFresh rt p
    let peak = 10 ** (-6/20)
    writeMixTrack rt 0 (-2) 0.5
    finishMix rt p >>= stereo "linked ceiling" (-peak,peak/4)
    writeMixTrack rt 0 0.1 0.1
    (held,_) <- finishMix rt p
    assert "limiter releases gradually" (held > 0 && held < 0.03)
    replicateM_ 6000 (finishMix rt p)
    writeMixTrack rt 0 0.1 0.1
    finishMix rt p >>= stereo "limiter returns to unity" (0.1,0.1)

spatialTests :: MixRuntime -> IO ()
spatialTests rt = do
  let echo = Delay (Echo 1 0.5 1 0 1)
  withPlan source (single echo) $ \p -> do
    installFresh rt p
    writeMixTrack rt 0 1 0
    forM_ [0..192::Int] $ \i -> do
      let expected = case i of
            48 -> (1,0)
            96 -> (0,0.5)
            144 -> (0.25,0)
            192 -> (0,0.125)
            _ -> (0,0)
      finishMix rt p >>= stereo ("independent echo impulse frame " ++ show i) expected
    resetMix rt
    silence <- replicateM 512 (finishMix rt p)
    assert "seek clears echo history" (all (==(0,0)) silence)
  let room = Reverb (Room 0.5 1 0.25 10 1)
  withPlan source (single room) $ \p -> do
    installFresh rt p
    writeMixTrack rt 0 1 1
    early <- replicateM (480+607) (finishMix rt p)
    assert "room onset includes predelay and line length" (all (==(0,0)) early)
    (firstL,_) <- finishMix rt p
    assert "first reflection at predicted frame" (firstL > 0)
    response <- replicateM 48000 (finishMix rt p)
    let energy samples = sum [l*l+r*r | (l,r) <- samples]
        front = energy (take 4800 response)
        back = energy (drop 43200 response)
        side = sum [(l-r)*(l-r) | (l,r) <- response]
    assert "stereo room has a bounded, decaying tail" (front > 0.01 && front < 6 && side > 0.01 && back < front * 1e-6)
    resetMix rt
    cleared <- replicateM 24000 (finishMix rt p)
    assert "reset invalidates all spatial memory" (all (==(0,0)) cleared)
  withPlan source (single (Delay (Echo 2000 0 0 0 1))) $ \p -> do
    installFresh rt p
    -- This impulse crosses the physical circular-buffer boundary.
    replicateM_ 65000 (finishMix rt p)
    writeMixTrack rt 0 0.5 (-0.75)
    replicateM_ 96000 (finishMix rt p)
    finishMix rt p >>= stereo "maximum delay ring wrap" (0.5,-0.75)

migrationTests :: MixRuntime -> IO ()
migrationTests rt = do
  let send = (defaultStrip "src"){stripOutput="hall"}
      echo = Insert (Just "tape") False (Delay (Echo 1 0.5 1 0 1))
      room = Insert (Just "air") False (Reverb (Room 1.4 1 0.35 2 0.35))
      a = (defaultStrip "hall"){stripInserts=[echo,room]}
      b = defaultStrip "other"
      names = [("src",False),("key",False)]
      original = Mixer [send] [a,b] []
      reindexed = Mixer [send] [b,a] []
      moved = Mixer [send] [b,a{stripInserts=fx (Peak 500 1 0) : stripInserts a}] []
  withPlan names original $ \old ->
    withPlan (reverse names) reindexed $ \new ->
      withPlan (reverse names) moved $ \changed ->
        withPlan names defaultMixer $ \off -> do
          installFresh rt old
          let begin = writeMixTrack rt 0 1 0 >> replicateM_ 24 (finishMix rt old)
          begin
          expected <- replicateM 8000 (finishMix rt old)
          resetMix rt
          begin
          installMix rt new >>= assert "index permutation does not request crossfade" . not
          installMix rt changed >>= assert "effect graph edit requests transition"
          actual <- replicateM 8000 (finishMix rt changed)
          assert "moving named stages preserves full echo and room history" (expected == actual)
          assert "oracle sensitive to a dropped tail" (any (/=(0,0)) expected)
          void (installMix rt off)
          void (installMix rt old)
          absent <- replicateM 8000 (finishMix rt old)
          assert "retired processors cannot leak tails after re-creation" (all (==(0,0)) absent)
  let makeBus n = (defaultStrip (T.pack ("bus" ++ show n))){stripInserts=[echo]}
      buses = map makeBus [0..7::Int]
      eight = Mixer [(defaultStrip "src"){stripOutput="bus0"}] buses []
  withPlan source eight $ \old -> withPlan source eight{mixBuses=reverse buses} $ \new -> do
    installFresh rt old
    writeMixTrack rt 0 1 0
    replicateM_ 20 (finishMix rt old)
    void (installMix rt new)
    replicateM_ 28 (finishMix rt new)
    finishMix rt new >>= stereo "all ring slots occupied" (1,0)
    readMixBus rt 7 >>= stereo "stem slot follows new order" (1,0)
    readMixBus rt 0 >>= stereo "unrelated return stays silent" (0,0)

-- Counters bracket the production mixer itself, after warm-up. No waveform
-- list is built here. This is deliberately separate from the device tests.
steady :: MixRuntime -> Plan -> Int -> Int -> IO ()
steady rt p tracks frames = go 0
  where
    feed !i !j
      | j >= tracks = pure ()
      | otherwise = do
          let x = 0.023 * fromIntegral ((i+j*7) `rem` 17 - 8)
              y = 0.019 * fromIntegral ((i*3+j) `rem` 19 - 9)
          writeMixTrack rt j x y
          feed i (j+1)
    go !i
      | i >= frames = pure ()
      | otherwise = do
          feed i 0
          (l,r) <- finishMix rt p
          if abs l <= 1 && abs r <= 1 then go (i+1) else fail "out-of-bounds or nonfinite limiter output"
{-# NOINLINE steady #-}

workloadTests :: MixRuntime -> IO ()
workloadTests rt = do
  let name i = T.pack ("track" ++ show i)
      names = [(name i, False) | i <- [0..63::Int]]
      room = Reverb (Room 1.8 1 0.45 12 0.25)
      key = Detector Nothing (-20) 12 110
      comp = Compressor key (Compression 4 6 0 1)
      echo = Delay (Echo 75 0.8 1 0.2 0.2)
      dip = DynamicEq key (Dip 1400 1 7)
      limiter = fx (Limiter (-1) 80)
      strip i ps = (defaultStrip (name i)){stripInserts=map fx ps}
      wet = (defaultStrip "room"){stripInserts=map fx [room,dip,Saturator 3 0.5]}
      track = (strip (0::Int) [Peak 1000 0.7 3,echo,comp]){stripSends=[Send "room" 0.25 False]}
      session = Mixer [track] [wet] [limiter]
      bus i = defaultStrip (T.pack ("bus" ++ show i))
      allBuses = map bus [0..15::Int]
      rack i = room : replicate (if i == 0 then 6 else 7) comp
      makeTrack i = (strip i (rack i))
        {stripSends = [Send (stripId s) 0.1 False | s <- take 8 allBuses]}
      full = Mixer (map makeTrack [0..7::Int]) allBuses [limiter]
      measure label ts mixer = withPlan ts mixer $ \p -> do
        installFresh rt p
        let !count = length ts
        steady rt p count 1024
        before <- getAllocationCounter
        steady rt p count 4800
        after <- getAllocationCounter
        start <- getMonotonicTimeNSec
        steady rt p count 48000
        stop <- getMonotonicTimeNSec
        putStrLn (label ++ " allocation/4800=" ++ show (before-after)
          ++ " elapsed_ms/48000=" ++ show (fromIntegral (stop-start)*1e-6 :: Double))
        assert "bounded optimized mixer allocation" (before-after <= 512)
  assert "inserts limited across channels" (isLeft (compileMixer names full{mixMaster=[limiter,limiter]}))
  measure "16 tracks, 1 bus, 7 inserts" (take 16 names) session
  measure "64 tracks, 16 buses, 64 sends, 64 inserts" names full

main :: IO ()
main = do
  codecTests
  graphTests
  withMixRuntime $ \rt -> do
    routingTests rt
    filterTests rt
    sidechainTests rt
    spatialTests rt
    migrationTests rt
    workloadTests rt
  putStrLn "Mixer graph, codec, routing, signal, migration and workload checks passed."
