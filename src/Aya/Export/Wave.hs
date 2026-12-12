{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Export.Wave
  ( WaveLayout, WaveMetrics(..), layoutWave, waveBytes, writeWaveHeader, seekWaveFrame
  , writeWaveBlock, emptyWaveMetrics, writeSpool, readSpool, foldTailBlock, differenceWave
  ) where

import Aya.Audio.Types (Frame, sampleRate)
import Aya.Export.Request (WaveFormat(..))
import Control.Monad (unless, when)
import Data.Bits (shiftR)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Builder as B
import qualified Data.ByteString.Lazy as LBS
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Int (Int32)
import Data.Text (Text)
import qualified Data.Vector.Storable as V
import qualified Data.Vector.Storable.Mutable as MV
import Data.Word (Word32)
import Foreign.Storable (sizeOf)
import GHC.Float (double2Float, float2Double)
import System.IO (Handle, IOMode(ReadMode, WriteMode), SeekMode(AbsoluteSeek), hGetBuf, hPutBuf, hSeek, withBinaryFile)

data WaveLayout = WaveLayout !WaveFormat !Frame !Int !BS.ByteString

data WaveMetrics = WaveMetrics
  { samplePeak :: !Double
  , overFullScale :: !Frame
  , clippedSamples :: !Frame
  , firstOutputFrame :: !(Maybe (Double, Double))
  , lastOutputFrame :: !(Maybe (Double, Double))
  }

emptyWaveMetrics :: WaveMetrics
emptyWaveMetrics = WaveMetrics 0 0 0 Nothing Nothing

layoutWave :: WaveFormat -> Frame -> [(Word32, Frame)] -> Bool -> Either Text WaveLayout
layoutWave format frames cues looping
  | frames <= 0 = Left "WAV must contain at least one frame"
  | riffSize > toInteger (maxBound :: Word32) = Left "WAV exceeds the RIFF size limit. Choose a shorter range."
  | otherwise = Right (WaveLayout format frames align header)
  where
    (align, formatBytes, fact) = case format of
      PCM16 -> (4, formatInfo 1 4 16, mempty)
      PCM24 -> (6, formatInfo 0xfffe 6 24 <> B.word16LE 22 <> B.word16LE 24 <>
                 B.word32LE 3 <> B.byteString pcmGuid, mempty)
      Float32 -> (8, formatInfo 3 8 32 <> B.word16LE 0, chunk "fact" (word frames))
    dataSize = toInteger frames * toInteger align
    meta = B.toLazyByteString $ chunk "fmt " formatBytes <> fact <> cueChunk cues <>
      (if looping then loopChunk frames else mempty)
    riffSize = 4 + toInteger (LBS.length meta) + 8 + dataSize
    header = LBS.toStrict $ B.toLazyByteString $
      B.byteString "RIFF" <> word riffSize <> B.byteString "WAVE" <> B.lazyByteString meta <>
      B.byteString "data" <> word dataSize
    pcmGuid = BS.pack [1,0,0,0, 0,0, 16,0, 128,0,0,170,0,56,155,113]
    formatInfo code bytes bits = B.word16LE code <> B.word16LE 2 <> word sampleRate <>
      word (sampleRate * fromIntegral bytes) <> B.word16LE bytes <> B.word16LE bits

word :: Integral a => a -> B.Builder
word = B.word32LE . fromIntegral

chunk :: BS.ByteString -> B.Builder -> B.Builder
chunk tag payload = B.byteString tag <> word bytes <> B.lazyByteString packed <>
  (if odd bytes then B.word8 0 else mempty)
  where
    packed = B.toLazyByteString payload
    bytes = LBS.length packed

cueChunk :: [(Word32, Frame)] -> B.Builder
cueChunk [] = mempty
cueChunk cues = chunk "cue " (word (length cues) <> foldMap cue cues)
  where
    cue (ident, offset) = B.word32LE ident <> word offset <> B.byteString "data" <>
      B.word32LE 0 <> B.word32LE 0 <> word offset

loopChunk :: Frame -> B.Builder
loopChunk frames = chunk "smpl" $ foldMap B.word32LE
  [0, 0, samplePeriod, 60, 0, 0, 0, 1, 0, 0, 0, 0, fromIntegral (frames - 1), 0, 0]
  where samplePeriod = round (1000000000 / fromIntegral sampleRate :: Rational)

writeWaveHeader :: WaveLayout -> Handle -> IO ()
writeWaveHeader (WaveLayout _ _ _ header) handle = BS.hPut handle header

waveBytes :: WaveLayout -> Integer
waveBytes (WaveLayout _ frames align header) = toInteger (BS.length header) + toInteger align * toInteger frames

seekWaveFrame :: WaveLayout -> Handle -> Frame -> IO ()
seekWaveFrame (WaveLayout _ _ align header) handle offset =
  hSeek handle AbsoluteSeek (toInteger (BS.length header) + toInteger align * toInteger offset)

writeWaveBlock :: WaveLayout -> Handle -> IORef WaveMetrics -> Frame -> V.Vector Double -> IO ()
writeWaveBlock (WaveLayout format frames _ _) handle meter offset samples = do
  unless (V.all encodable samples) (ioError (userError "Render contains a non-finite or unencodable sample"))
  LBS.hPut handle (B.toLazyByteString (V.foldr ((<>) . sampleBuilder format) mempty samples))
  modifyIORef' meter $ \metrics ->
    let (!peak, !over) = V.foldl' inspect (samplePeak metrics, overFullScale metrics) samples
    in WaveMetrics peak over (if format == Float32 then 0 else over)
         (if offset == 0 then pair 0 else firstOutputFrame metrics)
         (if blockEnd == frames then pair (V.length samples - 2) else lastOutputFrame metrics)
  where
    encodable value = not (isNaN value || isInfinite value ||
      (format == Float32 && isInfinite (double2Float value)))
    inspect (!peak, !over) value = (max peak (abs value), if abs value > 1 then over + 1 else over)
    blockEnd = offset + fromIntegral (V.length samples `quot` 2)
    pair index = (,) <$> (decodedSample format <$> (samples V.!? index))
                     <*> (decodedSample format <$> (samples V.!? (index + 1)))

sampleBuilder :: WaveFormat -> Double -> B.Builder
sampleBuilder PCM16 = B.int16LE . fromIntegral . quantize 32768
sampleBuilder PCM24 = \value ->
  let sample = quantize 8388608 value
  in B.word8 (fromIntegral sample) <> B.word8 (fromIntegral (sample `shiftR` 8)) <>
       B.word8 (fromIntegral (sample `shiftR` 16))
sampleBuilder Float32 = B.floatLE . double2Float

decodedSample :: WaveFormat -> Double -> Double
decodedSample PCM16 = (/32768) . fromIntegral . quantize 32768
decodedSample PCM24 = (/8388608) . fromIntegral . quantize 8388608
decodedSample Float32 = float2Double . double2Float

quantize :: Double -> Double -> Int32
quantize scale value = round (max (-scale) (min (scale - 1) (value * scale)))

-- Subtract two completed masters with identical, locally generated layouts.
-- Work after the loop fold, never subtract encoded integer sample words.
-- Little-endian IEEE Float is the native representation on Windows x64.
differenceWave :: WaveLayout -> FilePath -> FilePath -> FilePath -> IO WaveMetrics
differenceWave layout@(WaveLayout Float32 frames _ _) before after output =
  withBinaryFile before ReadMode $ \a ->
  withBinaryFile after ReadMode $ \b ->
  withBinaryFile output WriteMode $ \dest -> do
    seekWaveFrame layout a 0
    seekWaveFrame layout b 0
    writeWaveHeader layout dest
    meter <- newIORef emptyWaveMetrics
    let go !offset
          | offset >= frames = readIORef meter
          | otherwise = do
              let count = min 4096 (frames - offset)
              previous <- stereo a (fromIntegral count)
              next <- stereo b (fromIntegral count)
              let delta x y = float2Double (x - y)
              writeWaveBlock layout dest meter offset (V.zipWith delta next previous)
              go (offset + count)
    go 0
  where
    stereo :: Handle -> Int -> IO (V.Vector Float)
    stereo handle count = do
      values <- MV.new (2 * count)
      let bytes = 2 * count * sizeOf (0 :: Float)
      got <- MV.unsafeWith values $ \ptr -> hGetBuf handle ptr bytes
      unless (got == bytes) (ioError (userError "Incomplete intermediate master"))
      V.unsafeFreeze values
differenceWave _ _ _ _ = ioError (userError "Arrangement layers require a float32 layout")

-- Scratch storage covers only the prefix touched by the tail. Accumulate in
-- Double and encode that prefix once, even when a tail spans many cycles.
spoolBytesPerFrame :: Int
spoolBytesPerFrame = 2 * sizeOf (0 :: Double)

writeSpool :: Handle -> V.Vector Double -> IO ()
writeSpool handle values = V.unsafeWith values $ \ptr ->
  hPutBuf handle ptr (V.length values * sizeOf (0 :: Double))

readSpool :: Handle -> Int -> IO (V.Vector Double)
readSpool handle frames = readMutableSpool handle frames >>= V.unsafeFreeze

readMutableSpool :: Handle -> Int -> IO (MV.IOVector Double)
readMutableSpool handle frames = do
  values <- MV.new (2 * frames)
  let bytes = frames * spoolBytesPerFrame
  readBytes <- MV.unsafeWith values $ \ptr -> hGetBuf handle ptr bytes
  unless (readBytes == bytes) (ioError (userError "Loop scratch file is incomplete"))
  pure values

foldTailBlock :: Handle -> Frame -> Frame -> (Frame -> Double) -> V.Vector Double -> IO ()
foldTailBlock handle period tailOffset gain values
  | frameCount >= period = add 0 (fromIntegral period) (fromIntegral position) 0 values
  | otherwise = do
      let first = fromIntegral (min frameCount (period - position))
          remaining = fromIntegral frameCount - first
      add position first 0 0 (V.take (first * 2) values)
      when (remaining > 0) $
        add 0 remaining 0 (fromIntegral first) (V.drop (first * 2) values)
  where
    frameCount = fromIntegral (V.length values `quot` 2)
    position = tailOffset `rem` period
    add :: Frame -> Int -> Int -> Frame -> V.Vector Double -> IO ()
    add fileOffset count phase elapsed incoming = do
      let location = toInteger fileOffset * toInteger spoolBytesPerFrame
      hSeek handle AbsoluteSeek location
      merged <- readMutableSpool handle count
      V.imapM_ (\index sample -> do
        let (frame, channel) = index `quotRem` 2
            target = 2 * ((phase + frame) `rem` count) + channel
            weighted = sample * gain (tailOffset + elapsed + fromIntegral frame)
        MV.modify merged (+ weighted) target) incoming
      hSeek handle AbsoluteSeek location
      MV.unsafeWith merged $ \ptr -> hPutBuf handle ptr (count * spoolBytesPerFrame)
