{-# LANGUAGE BangPatterns #-}
module Aya.Analysis.Loudness
  ( Loudness, measureLoudness, integratedAtGain, loudnessAt
  , frameAtTenth, powerDb, amplitudeDb
  , Peak(..), measureTruePeak
  ) where

import Aya.Audio.Types (PCM(..))
import Control.Monad (guard)
import qualified Data.Vector.Storable as Samples
import qualified Data.Vector.Unboxed as Vector

data Loudness = Loudness
  { tenthEnergies :: !(Vector.Vector Double)
  , blockPowers :: !(Vector.Vector Double)
  , loudnessRate :: !Int
  }

powerDb :: Double -> Maybe Double
powerDb power = (10 * logBase 10 power) <$ guard (power > 0)

amplitudeDb :: Double -> Maybe Double
amplitudeDb amplitude = (20 * logBase 10 amplitude) <$ guard (amplitude > 0)

-- The grid is anchored to time zero, including rates that are odd multiples of 5 Hz.
frameAtTenth :: Int -> Int -> Int
frameAtTenth rate tenth = (rate * tenth + 5) `quot` 10

measureLoudness :: PCM -> Loudness
measureLoudness PCM{pcmSampleRate = rate, pcmChannels = channels, pcmFrames = frames, pcmSamples = samples} =
  Loudness bins powers rate
  where
    tenthsAtOrBeforeEnd = (frames * 10 + 4) `quot` rate
    bins = Vector.unfoldrN tenthsAtOrBeforeEnd nextBin (0, AtRest, AtRest)
    powers = Vector.generate (max 0 (tenthsAtOrBeforeEnd - 3)) $ \start ->
      intervalPower bins rate start (start + 4)
    (shelf, highPass) = kWeighting rate

    nextBin (!tenth, !left, !right) = Just $ scan
      (frameAtTenth rate tenth * channels)
      (frameAtTenth rate (tenth + 1) * channels) 0 left right
      where
        scan !i !end !sumSquares !l !r
          | i == end = (sumSquares, (tenth + 1, l, r))
          | otherwise =
              case kStep shelf highPass (readSample i) l of
                (!yl, !nextL) | channels == 1 -> scan (i + 1) end (sumSquares + yl * yl) nextL AtRest
                             | otherwise -> case kStep shelf highPass (readSample (i + 1)) r of
                                 (!yr, !nextR) -> scan (i + 2) end (sumSquares + yl * yl + yr * yr) nextL nextR
    readSample i = realToFrac (Samples.unsafeIndex samples i)

intervalPower :: Vector.Vector Double -> Int -> Int -> Int -> Double
intervalPower bins rate begin end =
  Vector.sum (Vector.slice begin (end - begin) bins) /
  fromIntegral (frameAtTenth rate end - frameAtTenth rate begin)

loudnessAt :: Loudness -> Int -> Int -> Maybe Double
loudnessAt Loudness{tenthEnergies, loudnessRate} end width
  | width <= 0 || end < width || end > Vector.length tenthEnergies = Nothing
  | otherwise = lufs (intervalPower tenthEnergies loudnessRate (end - width) end)

lufs :: Double -> Maybe Double
lufs power = subtract 0.691 <$> powerDb power

-- The absolute gate moves with gain, so an LUFS reading need not shift by
-- exactly the gain in dB. Re-evaluate the gates in power before converting to LUFS.
integratedAtGain :: Loudness -> Double -> Maybe Double
integratedAtGain Loudness{blockPowers} gainDb = do
  absoluteMean <- meanAbove absoluteThreshold
  finalMean <- meanAbove (max absoluteThreshold (absoluteMean / 10))
  (+ gainDb) <$> lufs finalMean
  where
    absoluteThreshold = 10 ** ((-70 + 0.691 - gainDb) / 10)
    meanAbove threshold = case Vector.foldl' add (0, 0 :: Int) blockPowers of
      (_, 0) -> Nothing
      (energy, count) -> Just (energy / fromIntegral count)
      where
        add (!energy, !count) value
          | value > threshold = (energy + value, count + 1)
          | otherwise = (energy, count)

data Biquad = Biquad !Double !Double !Double !Double !Double
data FilterState = AtRest | KState !Double !Double !Double !Double

{-# INLINE kStep #-}
kStep :: Biquad -> Biquad -> Double -> FilterState -> (Double, FilterState)
kStep shelf highPass input state = case state of
  AtRest -> go 0 0 0 0
  KState shelf1 shelf2 pass1 pass2 -> go shelf1 shelf2 pass1 pass2
  where
    go shelf1 shelf2 pass1 pass2 =
      case step shelf input shelf1 shelf2 of
        (!shelved, !s1, !s2) -> case step highPass shelved pass1 pass2 of
          (!output, !p1, !p2) -> (output, KState s1 s2 p1 p2)
    step (Biquad b0 b1 b2 a1 a2) x z1 z2 =
      let !y = b0 * x + z1 in (y, b1 * x - a1 * y + z2, b2 * x - a2 * y)

kWeighting :: Int -> (Biquad, Biquad)
kWeighting 48000 =
  ( Biquad 1.53512485958697 (-2.69169618940638) 1.19839281085285 (-1.69065929318241) 0.73248077421585
  , Biquad 1 (-2) 1 (-1.99004745483398) 0.99007225036621
  )
kWeighting rate = (shelf, highPass)
  where
    -- Bilinear transform of the shelf and RLB prototype used by De Man.
    shelf = let (k, qTerm, den) = prototype 1681.974450955533 0.7071752369554196
                highGain = 10 ** (3.999843853973347 / 20 :: Double)
                midGain = highGain ** 0.4996667741545416
            in Biquad ((highGain + midGain * qTerm + k*k) / den)
                 (2 * (k*k - highGain) / den) ((highGain - midGain * qTerm + k*k) / den)
                 (2 * (k*k - 1) / den) ((1 - qTerm + k*k) / den)
    highPass = let (k, qTerm, den) = prototype 38.13547087602444 0.5003270373238773
               in Biquad 1 (-2) 1 (2 * (k*k - 1) / den) ((1 - qTerm + k*k) / den)
    prototype frequency q =
      let k = tan (pi * frequency / fromIntegral rate)
          qTerm = k / q
      in (k, qTerm, 1 + qTerm + k*k)

data Peak = Peak
  { peakAmplitude :: !Double
  , peakFrame :: !Double
  , peakChannel :: !Int
  } deriving (Eq, Show)

-- ITU-R BS.1770-5 Annex 2. Each row is one input tap, in FIR order.
truePeakTaps :: Vector.Vector (Double, Double, Double, Double)
truePeakTaps = Vector.fromList
  [ ( 0.0017089843750, -0.0291748046875, -0.0189208984375, -0.0083007812500)
  , ( 0.0109863281250,  0.0292968750000,  0.0330810546875,  0.0148925781250)
  , (-0.0196533203125, -0.0517578125000, -0.0582275390625, -0.0266113281250)
  , ( 0.0332031250000,  0.0891113281250,  0.1015625000000,  0.0476074218750)
  , (-0.0594482421875, -0.1665039062500, -0.2003173828125, -0.1022949218750)
  , ( 0.1373291015625,  0.4650878906250,  0.7797851562500,  0.9721679687500)
  , ( 0.9721679687500,  0.7797851562500,  0.4650878906250,  0.1373291015625)
  , (-0.1022949218750, -0.2003173828125, -0.1665039062500, -0.0594482421875)
  , ( 0.0476074218750,  0.1015625000000,  0.0891113281250,  0.0332031250000)
  , (-0.0266113281250, -0.0582275390625, -0.0517578125000, -0.0196533203125)
  , ( 0.0148925781250,  0.0330810546875,  0.0292968750000,  0.0109863281250)
  , (-0.0083007812500, -0.0189208984375, -0.0291748046875,  0.0017089843750)
  ]

measureTruePeak :: PCM -> Peak
measureTruePeak PCM{pcmChannels = channels, pcmFrames = frames, pcmSamples = samples} =
  scan 0 (Peak 0 0 0)
  where
    scan !frame !best
      | frame == frames = best
      | channels == 1 = scan (frame + 1) (channelPeak frame 0 best)
      | otherwise = scan (frame + 1) (channelPeak frame 1 (channelPeak frame 0 best))

    channelPeak frame channel =
      let update amplitude offset current
            | amplitude > peakAmplitude current = Peak amplitude (fromIntegral frame + offset) channel
            | otherwise = current
          (p0, p1, p2, p3) = interpolate 0 (frame + 6) 0 0 0 0
          interpolate !tap !source !a !b !c !d
            | tap == Vector.length truePeakTaps = (abs a, abs b, abs c, abs d)
            | otherwise =
                let !x = readSample source channel
                    (!u, !v, !w, !z) = Vector.unsafeIndex truePeakTaps tap
                in interpolate (tap + 1) (source - 1) (a + u*x) (b + v*x) (c + w*x) (d + z*x)
      -- The symmetric FIR has 23.5 oversampled samples of group delay.
      in update p3 0.875 . update p2 0.625 . update p1 0.375 . update p0 0.125 .
         update (abs (readSample frame channel)) 0

    readSample frame channel
      | frame < 0 || frame >= frames = 0
      | otherwise = realToFrac (Samples.unsafeIndex samples (frame * channels + channel))
