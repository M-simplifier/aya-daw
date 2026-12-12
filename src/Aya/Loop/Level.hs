{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Reference power sets the musical level. The union of the stereo peaks
-- constrains every arrangement, including at the loop boundary.
module Aya.Loop.Level
  ( Meter, measure, measuredRms, Envelope, link, encodePeriod, Delivery(..)
  ) where

import Aya.Audio (Frame)
import Aya.Export.Wave (readSpool)
import Control.Monad.ST (runST)
import Data.ByteString.Builder (hPutBuilder, int16LE)
import Data.Int (Int16)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text (Text)
import qualified Data.Vector.Storable as V
import qualified Data.Vector.Storable.Mutable as MV
import qualified Data.Vector.Unboxed as U
import Data.Word (Word32)
import System.IO (Handle)

-- 5 ms at 48 kHz. Chunks contain whole detector blocks except the last.
block, chunk :: Int
block = 240
chunk = 32 * block

data Meter = Meter !Double !(U.Vector Double)
newtype Envelope = Envelope (U.Vector Double)

measuredRms :: Meter -> Double
measuredRms (Meter rms _) = rms

measure :: Frame -> Handle -> IO Meter
measure frames input = go frames 0 []
  where
    go !remaining !power !pieces
      | remaining == 0 =
          pure (Meter (sqrt (power / fromIntegral (frames * 2))) (U.concat (reverse pieces)))
      | otherwise = do
          let count = min chunk (fromIntegral remaining)
          pcm <- readSpool input count
          let peak k =
                let start = 2 * block * k
                    n = min (2 * block) (V.length pcm - start)
                in V.foldl' (\p x -> max p (abs x)) 0 (V.slice start n pcm)
              !peaks = U.generate ((count + block - 1) `quot` block) peak
              -- Keep L,R,L,R accumulation order across I/O boundaries.
              !next = V.foldl' (\e x -> e + x*x) power pcm
          go (remaining - fromIntegral count) next (peaks : pieces)

-- Each peak caps *both* endpoints of its block. The release reaches 32
-- blocks into the past, the attack 3 into the future. We never normalize
-- the quiet parts independently.
link :: Double -> NonEmpty Meter -> Either Text Envelope
link db (Meter reference first :| others)
  | reference <= 0 = Left "The reference mix is silent. Cannot set its RMS."
  | count == 0 || any wrongLength others = Left "Arrangements have different detector lengths."
  | otherwise = Right (Envelope (U.generate count gain))
  where
    wrongLength (Meter _ v) = U.length v /= count
    peaks = foldl' (\v (Meter _ other) -> U.zipWith max v other) first others
    count = U.length first
    base = 10 ** (db / 20) / reference
    gain k = base * visit (-32) 1
      where
        visit !d !best
          | d > 3 = best
          | otherwise =
              let p = peaks U.! ((k+d) `mod` count)
                  bound = 0.79 / max 1e-9 (base * p)
                  age = if d < 0 then fromIntegral (-d-1) / 32 else fromIntegral d / 3
              in visit (d+1) (min best (bound + (1-bound)*age))

-- A short final block advances on the same 240-frame clock. The endpoint
-- after the last block is the first gain, not a reset to unity.
gainAt :: Envelope -> Int -> Double
gainAt (Envelope values) frame =
  let (k,offset) = frame `quotRem` block
      f = fromIntegral offset / fromIntegral block
      next = if k+1 == U.length values then 0 else k+1
  in (values U.! k) * (1-f) + (values U.! next) * f

-- Seed by sample position, never by filename or state index. Two draws per
-- channel in LR order make identical arrangements bit-identical.
convert :: Word32 -> Double -> (Int16, Word32)
convert seed value = (fromIntegral code, b)
  where
    step n = 1664525*n + 1013904223
    a = step seed
    b = step a
    uniform n = fromIntegral n / 4294967296
    code = floor (value * 32766 + uniform a - uniform b + 0.5) :: Int

quantize :: Envelope -> Int -> Word32 -> V.Vector Double -> (V.Vector Int16, Word32)
quantize envelope offset seed samples = runST $ do
  out <- MV.new (V.length samples)
  let go !i !s
        | i >= V.length samples = (,s) <$> V.unsafeFreeze out
        | otherwise = do
            let g = gainAt envelope (offset + i `quot` 2)
                (l,mid) = convert s (samples V.! i * g)
                (r,next) = convert mid (samples V.! (i+1) * g)
            MV.write out i l
            MV.write out (i+1) r
            go (i+2) next
  go 0 seed

data Delivery = Delivery
  { outputPeak :: !Double
  , outputRms :: !Double
  , seamLeft :: !Double
  , seamRight :: !Double
  }

-- Measure the delivered codes, including dither. An intentionally empty
-- alternative stays digitally silent throughout, including across the seam.
encodePeriod :: Frame -> Envelope -> Meter -> Handle -> Handle -> IO Delivery
encodePeriod frames envelope meter input output = go 0 77 0 0 Nothing
  where
    go !offset !seed !power !high !start = do
      let n = min chunk (fromIntegral frames - offset)
      samples <- readSpool input n
      let (codes, next) = if measuredRms meter == 0 then (V.replicate (2*n) 0,seed)
                          else quantize envelope offset seed samples
          decode q = fromIntegral q / 32768 :: Double
          !sumSq = V.foldl' (\e q -> let x = decode q in e + x*x) power codes
          !peak = V.foldl' (\p q -> max p (abs (decode q))) high codes
          at i = decode (codes V.! i)
          (!l,!r) = maybe (at 0, at 1) id start
      hPutBuilder output (V.foldr (\q b -> int16LE q <> b) mempty codes)
      if offset + n == fromIntegral frames
        then pure (Delivery peak (sqrt (sumSq / fromIntegral (2*frames)))
                     (abs (l - at (2*n-2))) (abs (r - at (2*n-1))))
        else go (offset+n) next sumSq peak (Just (l,r))
