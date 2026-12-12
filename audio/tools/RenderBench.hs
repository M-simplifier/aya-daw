{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
-- Compiles against both the 0.2.0 and current audio source trees.
module Main (main) where

import Aya.Audio.Kernel
import Aya.Audio.Plan
import Aya.Audio.Types
import Control.Exception (bracket)
import Control.Monad (forM_, unless)
import Data.Bits (xor)
import qualified Data.Text as Text
import qualified Data.Vector.Storable as Vector
import Data.Word (Word64)
import Foreign (free, mallocBytes, mallocArray, plusPtr, peekElemOff)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Conc (getAllocationCounter)
import GHC.Float (castFloatToWord32)
import System.Mem (performGC)
import Text.Printf (printf)

main :: IO ()
main = do
  putStrLn "case,frames,wall_ns,ns_per_frame,allocation_bytes,hash"
  forM_ workloads $ \(name,source) -> do
    prepared <- either (fail . show) pure (preparePlan source)
    withRuntime $ \runtime -> bracket (mallocBytes (preparedBytes prepared)) free $ \plan ->
      bracket (mallocArray (2*frames)) free $ \out -> do
        writePlan plan prepared
        installPlan runtime plan
        applyCommand runtime plan 1 0 0 0 0 0
        let play !offset
              | offset == frames = pure ()
              | otherwise = do
                  processBlock runtime plan (out `plusPtr` (8*offset)) block
                  play (offset+block)
        processBlock runtime plan out (10*block)
        performGC
        start <- getMonotonicTimeNSec
        before <- getAllocationCounter
        play 0
        after <- getAllocationCounter
        end <- getMonotonicTimeNSec
        samples <- Vector.generateM (frames*2) (peekElemOff out)
        overflow <- runtimeOverflows runtime
        unless (overflow == 0 && Vector.all (\x -> abs x <= 1) samples
               && Vector.any (/=0) samples) (fail ("invalid output: " ++ name))
        let !digest = Vector.foldl' hash 14695981039346656037 samples
            elapsed = end-start
        printf "%s,%d,%d,%.3f,%d,%016x\n" name frames elapsed
          (fromIntegral elapsed / fromIntegral frames :: Double) (before-after) digest
  where
    block = 480
    frames = block * 100
    hash :: Word64 -> Float -> Word64
    hash h sample = (h `xor` fromIntegral (castFloatToWord32 sample))*1099511628211

workloads :: [(String,AudioPlan)]
workloads =
  [ ("single",fixture 1 1 [Lead])
  , ("sparse32",fixture 32 1 [Lead])
  , ("band",fixture 12 24 [Bass,Pad,Bell,Lead,Pluck,Kick,Snare,Hat,Wobble,Synth,Sample])
  , ("dense",fixture 32 256 [Bass,Pad,Bell,Lead,Pluck,Kick,Snare,Hat])
  , ("chords",fixture 32 256 [Pad])
  ]

fixture :: Int -> Int -> [Instrument] -> AudioPlan
fixture trackCount voiceCount instruments = AudioPlan 120 72000 0.05 Nothing tracks notes assets
  where
    name i = Text.pack (show i)
    patch = defaultPatch {patchAttack=0.001,patchRelease=0.02,patchDelaySend=0.1,patchDelayBeats=0.125}
    tracks = [AudioTrack (name i) instrument 0.23 (fromIntegral (i `mod` 7)/3-1) False patch
                (if instrument == Sample then Just "p" else Nothing)
                [Automation Cutoff [(0,12000),(36000,2300),(71000,10000)] | i < min 4 voiceCount]
             | (i,instrument) <- zip [0..trackCount-1] (cycle instruments)]
    notes = [AudioNote (name i) (name (i `mod` trackCount)) (fromIntegral ((i*17) `mod` 113))
               68000 (90+fromIntegral (i `mod` 32)*23.125+fromIntegral (i `quot` 32)*13.333333) 0.6
            | i <- [0..voiceCount-1]]
    assets = [AudioSample "p" (PCM 44100 2 100000
                (Vector.generate 200000 (\i -> realToFrac (sin (fromIntegral i*0.03)*0.1 :: Double))))
             | Sample `elem` instruments]
