{-# LANGUAGE BangPatterns #-}
module Aya.Analysis.Spectrum
  ( Band(..), analysisBands, Spectrum, prepareSpectrum, bandPowers, bandLevels ) where

import Aya.Analysis.Loudness (powerDb)
import Aya.Audio.Types (PCM(..))
import Control.Monad (when)
import Control.Monad.ST (ST, runST)
import Data.Bits ((.&.), shiftL, shiftR)
import Data.List (findIndex)
import qualified Data.Vector.Storable as Samples
import qualified Data.Vector.Unboxed as Vector
import qualified Data.Vector.Unboxed.Mutable as Mutable

data Band = Band { lowHz :: !Int, highHz :: !Int }
  deriving (Eq, Show)

analysisBands :: [Band]
analysisBands = zipWith Band edges (drop 1 edges)
  where
    edges = [20, 60, 120, 250, 500, 1000, 2000, 4000, 8000, 12000, 16000, 20000]

data Spectrum = Spectrum
  { fftSize :: !Int
  , nyquist :: !Double
  , bitReversal :: !(Vector.Vector Int)
  , taper :: !(Vector.Vector Double)
  , twiddles :: !(Vector.Vector (Double, Double))
  , binBands :: !(Vector.Vector Int)
  }

prepareSpectrum :: Int -> Spectrum
prepareSpectrum rate = Spectrum size nyq reversed weights rotations assignments
  where
    size = until (>= (rate + 15) `quot` 16) (* 2) 1
    nyq = fromIntegral rate / 2
    reversed = Vector.generate size $ \index -> reverseBits size index 0
    reverseBits 1 !_ !result = result
    reverseBits left !index !result =
      reverseBits (left `shiftR` 1) (index `shiftR` 1) ((result `shiftL` 1) + (index .&. 1))
    weights = Vector.generate size $ \index ->
      sin (pi * (fromIntegral index + 0.5) / fromIntegral size)
    rotations = Vector.generate (size `quot` 2) $ \index ->
      let angle = -2 * pi * fromIntegral index / fromIntegral size in (cos angle, sin angle)
    assignments = Vector.generate (size `quot` 2 + 1) $ \index ->
      let hz = fromIntegral index * fromIntegral rate / fromIntegral size :: Double
          contains (Band lo hi) = fromIntegral lo <= hz && hz < fromIntegral hi
      in maybe (-1) id (findIndex contains analysisBands)

bandLevels :: Spectrum -> Vector.Vector Double -> [Maybe Double]
bandLevels spectrum powers = zipWith toLevel analysisBands (Vector.toList powers)
  where
    toLevel band power
      | fromIntegral (highHz band) > nyquist spectrum = Nothing
      | otherwise = powerDb power

-- With a half-hop sine taper, the squared weights on each input sample sum to
-- one even at the edges. Parseval thus gives mean-square power per channel.
bandPowers :: Spectrum -> PCM -> Int -> Int -> Vector.Vector Double
bandPowers Spectrum{fftSize, bitReversal, taper, twiddles, binBands} pcm start end = runST compute
  where
    compute :: forall s. ST s (Vector.Vector Double)
    compute = do
      sums <- Mutable.replicate (length analysisBands) 0
      real <- Mutable.unsafeNew fftSize
      imag <- Mutable.unsafeNew fftSize
      let process !origin
            | origin >= end = pure ()
            | otherwise = do
                fill real imag origin 0
                fft fftSize twiddles real imag
                collect real imag sums 0
                process (origin + fftSize `quot` 2)
      process (start - fftSize `quot` 2)
      powers <- Vector.unsafeFreeze sums
      pure (Vector.map (/ fromIntegral (fftSize * (end - start) * channels)) powers)

    channels = pcmChannels pcm
    samples = pcmSamples pcm
    fill :: Mutable.MVector s Double -> Mutable.MVector s Double -> Int -> Int -> ST s ()
    fill real imag origin = go
      where
        go !index
          | index == fftSize = pure ()
          | otherwise = do
              let frame = origin + index
                  target = Vector.unsafeIndex bitReversal index
                  weight = Vector.unsafeIndex taper index
                  sample channel = realToFrac (Samples.unsafeIndex samples (frame * channels + channel)) * weight
                  inWindow = frame >= start && frame < end
              Mutable.unsafeWrite real target (if inWindow then sample 0 else 0)
              Mutable.unsafeWrite imag target (if inWindow && channels == 2 then sample 1 else 0)
              go (index + 1)

    collect :: Mutable.MVector s Double -> Mutable.MVector s Double -> Mutable.MVector s Double -> Int -> ST s ()
    collect real imag sums = go
      where
        half = fftSize `quot` 2
        powerAt index = do
          r <- Mutable.unsafeRead real index
          i <- Mutable.unsafeRead imag index
          pure (r * r + i * i)
        go !bin
          | bin > half = pure ()
          | otherwise = do
              let band = Vector.unsafeIndex binBands bin
              when (band >= 0) $ do
                -- For packed L+iR, conjugate bin pairs cancel the L/R cross terms.
                a <- powerAt bin
                b <- if bin == 0 || bin == half then pure 0 else powerAt (fftSize - bin)
                Mutable.unsafeModify sums (+ (a + b)) band
              go (bin + 1)

fft :: Int -> Vector.Vector (Double, Double) -> Mutable.MVector s Double -> Mutable.MVector s Double -> ST s ()
fft size rotations real imag = stage 2
  where
    stage !width
      | width > size = pure ()
      | otherwise = block 0 >> stage (width * 2)
      where
        half = width `quot` 2
        stride = size `quot` width
        block !start
          | start == size = pure ()
          | otherwise = butterfly start 0 >> block (start + width)
        butterfly !start !offset
          | offset == half = pure ()
          | otherwise = do
              let a = start + offset
                  b = a + half
                  (c, s) = Vector.unsafeIndex rotations (offset * stride)
              ar <- Mutable.unsafeRead real a
              ai <- Mutable.unsafeRead imag a
              br <- Mutable.unsafeRead real b
              bi <- Mutable.unsafeRead imag b
              let tr = c * br - s * bi
                  ti = c * bi + s * br
              Mutable.unsafeWrite real a (ar + tr)
              Mutable.unsafeWrite imag a (ai + ti)
              Mutable.unsafeWrite real b (ar - tr)
              Mutable.unsafeWrite imag b (ai - ti)
              butterfly start (offset + 1)
