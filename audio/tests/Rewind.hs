{-# LANGUAGE OverloadedStrings #-}
module Rewind (checks, benchmark) where

import Aya.Audio
import qualified Aya.Audio.Mix as Mix
import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, throwIO, try)
import Control.Monad (forM_, unless, void)
import Data.Either (isLeft)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (transpose)
import qualified Data.Text as Text
import qualified Data.Vector.Storable as V
import Data.Word (Word32)
import GHC.Clock (getMonotonicTimeNSec)
import System.Mem (performGC)

type Audio = V.Vector Float
type Window = (Frame, Frame)
type Sink = Int -> Frame -> [(RenderTarget,Audio)] -> IO ()
type Reader = [Window] -> [RenderTarget] -> Sink -> IO (Either AudioError SeekStats)

check :: String -> Bool -> IO ()
check name ok = unless ok (fail ("Rewind failed: " ++ name))

accept :: Either AudioError a -> IO a
accept = either (fail . show) pure

-- Cover every instrument around a busy onset, then let two long voices
-- carry nonlinear processing and delay rings through their wrap points.
music :: AudioPlan
music = (AudioPlan 170 end 0.72 (Just (23,4181)) tracks notes [sample])
  { planMixer = Mix.Mixer [lead] [room] (rack [Mix.Saturator 9 0.87, Mix.Limiter (-1) 50])
  , planTempoEvents = [(33,211),(7917,89),(10031,184),(193013,70),(196017,225)]
  }
  where
    end = 206543
    names = zip [0::Int ..] [minBound .. maxBound]
    ident = Text.pack . show
    sample = AudioSample "grain" (PCM 44100 2 6000 (V.generate 12000
      (\i -> realToFrac (0.37 * sin (0.0171 * fromIntegral i :: Double)))))
    patch kind = defaultPatch
      { patchAttack = 0.001, patchRelease = 0.012
      , patchDelayBeats = 0.125, patchDelayFeedback = 0.62
      , patchDelaySend = if kind `elem` [Lead,Sample] then 0.74 else 0 }
    lanes kind = [Automation Cutoff [(0,500),(9421,17000),(end,2300)],
                  Automation Pan [(0,-0.6),(end,0.7)]] ++
      [Automation parameter [(0,0.2),(777,0.81),(4123,0.05)]
        | parameter <- [Pedal,Expression,PmIndex], supportsParameter kind parameter]
    tracks = [AudioTrack (ident i) i 0.28 0 False (patch i)
                (if i == Sample then Just "grain" else Nothing) (lanes i)
              | (_,i) <- names]
    notes = [let at = 37 * fromIntegral n
                 duration = if i `elem` [Lead,Bass] then end-at else 8501
             in AudioNote (ident i) (ident i) at duration (95.125 + fromIntegral n * 29.21) 0.84
             | (n,i) <- names]
    rack = map (Mix.Insert Nothing False)
    key = Mix.Detector (Just "Bass") (-44) 0.5 65
    lead = (Mix.defaultStrip "Lead")
      { Mix.stripOutput = "hall"
      , Mix.stripInserts = rack [Mix.Compressor key (Mix.Compression 4 5 2 1)
        , Mix.Delay (Mix.Echo 87.29 0.51 0.7 0.12 0.4)] }
    room = (Mix.defaultStrip "hall")
      { Mix.stripInserts = rack [Mix.Reverb (Mix.Room 0.9 1.3 0.4 11 0.34)
        , Mix.DynamicEq key (Mix.Dip 330 1 6)] }

outputs :: [RenderTarget]
outputs = [BusStem "hall",Master,RawMaster,TrackStem "Lead",TrackStem "Sample",
           TrackStem "Piano",TrackStem "Fracture"]

reference :: AudioPlan -> Frame -> [RenderTarget] -> IO [Audio]
reference plan end targets = do
  pieces <- newIORef []
  streamAudio plan 0 end targets (\_ block -> modifyIORef' pieces (map snd block :)) >>= accept
  map V.concat . transpose . reverse <$> readIORef pieces

-- Compare IEEE bit patterns, including signed zero. Retain blocks until
-- the producer has finished to detect accidental sharing of scratch space.
verify :: [Audio] -> Reader -> [Window] -> [RenderTarget] -> IO SeekStats
verify expected reader windows targets = do
  pieces <- newIORef []
  stats <- reader windows targets
    (\i frame taps -> modifyIORef' pieces ((i,frame,taps):)) >>= accept
  blocks <- reverse <$> readIORef pieces
  let bits :: Audio -> V.Vector Word32
      bits = V.unsafeCast
      walk _ [] [] = pure ()
      walk i ((a,b):rest) ((number,at,taps@((_,first):_)):more) = do
        let n = V.length first
            after = at + fromIntegral (n `quot` 2)
        check "order, offsets, length, target identity"
          (i == number && a == at && even n && n > 0 && n <= 8192 && after <= b
           && map fst taps == targets && length expected == length taps)
        forM_ (zip expected taps) $ \(full,(target,audio)) -> do
          let cut = V.slice (fromIntegral at*2) n full
          check ("bitwise equality at " ++ show (i,at,target)) (bits audio == bits cut)
        if after == b then walk (i+1) rest more else walk i ((after,b):rest) more
      walk _ _ _ = fail "Missing or unexpected window, block or tap"
  walk 0 windows blocks
  check "emitted length" (emittedFrames stats == sum [b-a | (a,b) <- windows])
  check "snapshot bound" (checkpointBytes stats <= 128*1024*1024)
  pure stats

checks :: IO ()
checks = do
  let plan = music
      end = 215907
      total = renderLength plan
      back = [(193013,199801),(191999,193504),(0,1),(771,6431),(31,32),
              (32,33),(33,9001),(7917,10491),(193013,199801),(206543,end),
              (206791,207133),(193014,197125),(193013,193015),(0,7917)]
      hints = 0 : map fst back
      split = zip cuts (drop 1 cuts)
      cuts = [0,1,31,32,33,34,111,777,4095,4096,4097,7917,7918,10031,
              131071,131072,192112,193013,193014,193015,196017,206542,206543,end]
  full <- reference plan total outputs
  check "each observed output sounds" (all (V.any (/=0)) full)
  contiguous <- verify full (streamWindows plan) split outputs
  check "forward path takes no snapshots" (contiguous == SeekStats end 0 0 0)
  let lastTail = [(total-31,total),(total-17,total-1),(total-31,total)]
  void (verify full (streamWindows plan) lastTail outputs)
  cold <- verify full (streamWindows plan) back outputs
  check "one-pass backward reads reuse history" (checkpointRestores cold > 0 &&
    replayedFrames cold < sum (map fst back) && checkpointBytes cold > 0)
  index <- buildSeekIndex plan hints >>= accept
  check "exact hints" (all (`elem` seekFrames index) hints)
  performGC
  let indexed = streamIndexed index
  aborted <- try (indexed back outputs (\_ _ _ -> fail "cancelled"))
    :: IO (Either IOException (Either AudioError SeekStats))
  check "sink exception propagated" (isLeft aborted)
  -- One reader can fail or finish without altering a second reader.
  done <- newEmptyMVar
  void (forkFinally (verify (reverse full) indexed (reverse back) (reverse outputs))
          (putMVar done))
  warm <- verify full indexed back outputs
  other <- takeMVar done >>= either throwIO pure
  check "indexed exact starts have no pre-roll"
    (replayedFrames warm == 0 && replayedFrames other == 0 && checkpointRestores warm > 0)
  offGrid <- verify full indexed [(193019,194000),(206833,208891)] outputs
  check "nearest earlier checkpoints" (replayedFrames offGrid == 5+42)
  -- More candidate positions than slots. Keep deterministic coverage of
  -- arbitrary chunk sizes and jumps beyond the hand-picked event edges.
  let seeds = take 192 (iterate (\x -> 48271*x `mod` 2147483647) 17)
      scattered = [(a,a + 1 + x `quot` 31 `mod` 2048)
                  | x <- seeds, let a = x `mod` (end-2048)]
  scatteredStats <- verify full (streamWindows plan) scattered outputs
  check "bounded random-access replay" (checkpointRestores scatteredStats > 64 &&
    replayedFrames scatteredStats < sum (map fst scattered))
  putStrLn ("rewind_batch=" ++ show cold ++ "\nrewind_index=" ++ show warm)
  rejectionChecks plan indexed
  cueChecks plan
  bendChecks plan full
  budgetChecks

rejectionChecks :: AudioPlan -> Reader -> IO ()
rejectionChecks plan indexed = do
  let beyond = renderLength plan + 1
      rejected _ _ _ = fail "invalid input reached a sink"
  forM_ [streamWindows plan,indexed] $ \reader ->
    forM_ [([],outputs), ([(0,1),(-1,8)],outputs), ([(1,1)],outputs),
           ([(1,2),(2,beyond)],outputs), ([(0,1)],[Master,Master]),
           ([(0,2)],[BusStem "absent"])] $ \(windows,targets) ->
      reader windows targets rejected >>= check "all requests rejected before delivery" . isLeft
  forM_ [[-1],[0,renderLength plan]] $ \bad ->
    buildSeekIndex plan bad >>= check "invalid hint" . isLeft
  buildSeekIndex (plan {planLoop=Just (90,32)}) [0] >>= check "loop validated first" . isLeft

cueChecks :: AudioPlan -> IO ()
cueChecks plan = do
  let cut = plan {planSilenceFrame=Just 3221}
      windows = [(2999,3567),(2981,3477),(3221,4000),(2981,3222)]
  full <- reference cut 4000 outputs
  check "cue reaches exact silence" (all (V.all (==0) . V.drop (2*3221)) full)
  void (verify full (streamWindows cut) windows outputs)

bendChecks :: AudioPlan -> [Audio] -> IO ()
bendChecks plan straight = do
  let lane = Automation Bend [(29,0),(31,1.9),(32,-0.81),(731,0.17),(4077,-2.2),
                               (4096,7),(4097,-3.7),(193013,0.8),(206543,-0.4)]
      bend track
        | supportsParameter (trackInstrument track) Bend =
            track {trackAutomation = lane : trackAutomation track}
        | otherwise = track
      moving = plan {planTracks = map bend (planTracks plan)}
      windows = [(206542,207091),(31,4001),(4097,9150),(4096,4097),
                 (4076,4201),(32,4105),(193013,193201),(206543,207001)]
  full <- reference moving 207091 outputs
  check "pitch curve changed the signal"
    (or (zipWith (\plain bent -> V.take (V.length bent) plain /= bent) straight full))
  void (verify full (streamWindows moving) windows outputs)

-- Width of a single worst-case snapshot (64 four-second sends) reserves
-- exactly one nonzero slot. The best choice for these hints is frame 11.
budgetChecks :: IO ()
budgetChecks = do
  let track i = AudioTrack (Text.pack (show i)) Lead 0.5 0 False
                  (defaultPatch {patchDelayBeats=8}) Nothing []
      plan = AudioPlan 120 200 1 Nothing (map track [1..64::Int])
               [AudioNote "one" "1" 0 200 330.25 1] []
      hints = [17,11,3,17,5]
  index <- buildSeekIndex plan hints >>= accept
  check "minimax one-slot placement" (seekFrames index == [0,11])
  let windows = [(17,18),(3,5),(11,15),(5,6)]
  full <- reference plan 32 [Master]
  check "one-slot signal is audible" (any (V.any (/=0)) full)
  void (verify full (streamIndexed index) windows [Master])
  void (verify full (streamWindows plan) windows [Master])

-- Non-gating elapsed times on the same plan and complete taps. The checks
-- above gate sample identity and work counts independent of machine load.
benchmark :: IO ()
benchmark = do
  let windows = [(a,a+4091) | a <- [193013,188103,195119,191191,193013,195119,188103,191191]]
      sink :: Sink
      sink _ _ _ = pure ()
      timed label action = do
        start <- getMonotonicTimeNSec
        result <- action
        stop <- getMonotonicTimeNSec
        putStrLn (label ++ "_ms=" ++ show (fromIntegral (stop-start) / 1e6 :: Double))
        pure result
  timed "individual" $ forM_ windows $ \(a,b) ->
    streamAudio music a b outputs (sink 0) >>= accept
  batched <- timed "batched" (streamWindows music windows outputs sink >>= accept)
  index <- timed "build" (buildSeekIndex music (map fst windows) >>= accept)
  reused <- timed "reused" (streamIndexed index windows outputs sink >>= accept)
  putStrLn ("individual_skipped=" ++ show (sum (map fst windows)) ++
            "\nbatched=" ++ show batched ++ "\nreused=" ++ show reused)
