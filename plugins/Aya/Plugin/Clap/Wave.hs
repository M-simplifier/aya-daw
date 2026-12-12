{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Plugin.Clap.Wave
  ( Encoding(..), readBounded, readStereo, render
  ) where

import qualified Aya.Audio.Types as Audio
import qualified Aya.Audio.Wave as Audio
import Aya.Plugin.Clap.Native (Host, PluginIO, begin, blockFrames, fileIO, finish, processBlock, reportedTail)
import Aya.Project (problem)
import Control.Monad (unless, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Data.Aeson (Value, object, (.=))
import qualified Data.ByteString as BS
import qualified Data.ByteString.Builder as Builder
import qualified Data.ByteString.Lazy as LBS
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector.Storable as V
import Data.Word (Word8)
import Foreign (Ptr, advancePtr, allocaArray, peekElemOff)
import GHC.Float (float2Double)
import System.IO (Handle, IOMode(ReadMode, WriteMode), hFileSize, hPutBuf, withBinaryFile)

data Encoding = Float32 | PCM24
  deriving stock (Eq, Show)

data Meters = Meters
  { peak :: !Float
  , overFullScale :: !Int
  , clipped :: !Int
  }

readBounded :: Text -> Int -> FilePath -> PluginIO BS.ByteString
readBounded field capacity path = do
  readResult <- fileIO field $ withBinaryFile path ReadMode $ \handle -> do
    size <- hFileSize handle
    if size > toInteger capacity
      then pure (Left (problem field "file-capacity" ("File exceeds " <> Text.pack (show capacity) <> " bytes.")))
      else do
        bytes <- BS.hGet handle (fromInteger size + 1)
        pure $ if toInteger (BS.length bytes) == size then Right bytes
          else Left (problem field "file-changed" "The file changed size during the read.")
  either throwE pure readResult

readStereo :: FilePath -> PluginIO Audio.PCM
readStereo path = do
  bytes <- readBounded "input" (200 * 1024 * 1024) path
  pcm <- case Audio.decodeWave bytes of
    Left (Audio.AudioError message) -> throwE (problem "input" "wave" message)
    Right pcm -> pure pcm
  unless (Audio.pcmChannels pcm == 2) $
    throwE (problem "input" "stereo-required" "Supply a stereo WAV export.")
  pure pcm

render :: Ptr Host -> Audio.PCM -> Int -> Encoding -> FilePath -> PluginIO Value
render host input tailFrames encoding output = do
  latency <- begin host rate
  when (latency > 10 * rate) $
    throwE (problem "clap.plugin" "latency-capacity" "The plugin reported more than 10 seconds of latency.")
  tailReport <- reportedTail host
  let frames = Audio.pcmFrames input + tailFrames
  writeResult <- fileIO "output" $ withBinaryFile output WriteMode $ \handle ->
    runExceptT (renderFrames handle frames latency)
  meters <- either throwE pure writeResult
  finish host
  pure $ object
    [ "sampleRate" .= rate, "channels" .= (2 :: Int)
    , "encoding" .= (case encoding of Float32 -> ("float32" :: Text); PCM24 -> "pcm24")
    , "bitsPerSample" .= (case encoding of Float32 -> (32 :: Int); PCM24 -> 24)
    , "inputFrames" .= Audio.pcmFrames input, "frames" .= frames, "tailFrames" .= tailFrames
    , "duration" .= (fromIntegral frames / fromIntegral rate :: Double)
    , "latencyFrames" .= latency, "reportedTailFrames" .= tailReport
    , "peak" .= float2Double (peak meters), "overFullScaleSamples" .= overFullScale meters
    , "clippedSamples" .= clipped meters
    ]
  where
    rate = Audio.pcmSampleRate input
    renderFrames handle frames latency = ExceptT $ do
      writeHeader encoding handle rate frames
      V.unsafeWith (Audio.pcmSamples input) $ \source ->
        allocaArray (2 * blockFrames) $ \destination ->
          allocaArray (6 * blockFrames) $ \encoded ->
            runExceptT (blocks source destination (writeBlock encoding handle encoded) frames latency)
    blocks :: Ptr Float -> Ptr Float -> (Ptr Float -> Int -> IO ()) -> Int -> Int -> PluginIO Meters
    blocks source destination write frames latency = loop 0 (Meters 0 0 0)
      where
        total = frames + latency
        inputFrames = Audio.pcmFrames input
        loop !position !meters
          | position >= total = pure meters
          | otherwise = do
              let framesThisBlock = min blockFrames (total - position)
                  readStart = min position inputFrames
                  readFrames = min (inputFrames - readStart) framesThisBlock
                  discardFrames = max 0 (min framesThisBlock (latency - position))
                  writePointer = destination `advancePtr` (2 * discardFrames)
                  writeFrames = framesThisBlock - discardFrames
              processBlock host position framesThisBlock readFrames
                (source `advancePtr` (2 * readStart)) destination
              -- Check the discarded preroll too, before it can hide a broken effect.
              discarded <- liftIO (measure encoding destination (2 * discardFrames) (Meters 0 0 0))
              measured <- liftIO (measure encoding writePointer (2 * writeFrames) meters)
              case (discarded, measured) of
                (Just _, Just next) -> do
                  liftIO (write writePointer writeFrames)
                  loop (position + framesThisBlock) next
                _ -> throwE (problem "clap.plugin" "nonfinite-output"
                     ("Plugin produced a nonfinite sample in the block beginning at frame " <>
                      Text.pack (show position) <> "."))

measure :: Encoding -> Ptr Float -> Int -> Meters -> IO (Maybe Meters)
measure encoding source samples = loop 0
  where
    loop !index !meters
      | index == samples = pure (Just meters)
      | otherwise = do
          value <- peekElemOff source index
          if isNaN value || isInfinite value then pure Nothing else
            loop (index + 1) Meters
              { peak = max (peak meters) (abs value)
              , overFullScale = overFullScale meters + fromEnum (abs value > 1)
              , clipped = clipped meters + fromEnum
                  (encoding == PCM24 && (value < -1 || value > 1 - 1 / 8388608))
              }

writeHeader :: Encoding -> Handle -> Int -> Int -> IO ()
writeHeader PCM24 handle rate frames = Audio.writeWaveHeaderAtRate handle rate 2 (fromIntegral frames)
writeHeader Float32 handle rate frames = LBS.hPut handle . Builder.toLazyByteString $
  Builder.byteString "RIFF" <> word (50 + dataBytes) <> Builder.byteString "WAVEfmt " <>
  word 18 <> Builder.word16LE 3 <> Builder.word16LE 2 <> word rate <> word (rate * 8) <>
  Builder.word16LE 8 <> Builder.word16LE 32 <> Builder.word16LE 0 <>
  Builder.byteString "fact" <> word 4 <> word frames <> Builder.byteString "data" <> word dataBytes
  where
    word = Builder.word32LE . fromIntegral
    dataBytes = 8 * frames

writeBlock :: Encoding -> Handle -> Ptr Word8 -> Ptr Float -> Int -> IO ()
writeBlock PCM24 handle scratch source frames = Audio.writePCM24BlockChannels handle 2 source scratch frames
writeBlock Float32 handle _ source frames =
  -- The supported worker is Windows x64, with little-endian IEEE float32.
  hPutBuf handle source (8 * frames)
