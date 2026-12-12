{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Aya.Analysis
import Aya.Audio.Types (PCM(..))
import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (try)
import Control.Monad (forM_, unless)
import Data.Aeson (FromJSON, Key, Value(..), eitherDecode, toJSON, withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.Bits (shiftR)
import qualified Data.ByteString as Bytes
import qualified Data.ByteString.Builder as Builder
import qualified Data.ByteString.Lazy as Lazy
import Data.Int (Int32)
import qualified Data.Vector.Storable as Samples
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

main :: IO ()
main = withSystemTempDirectory "aya-analysis" $ \dir -> do
  checkWavFormats dir
  checkIntersamplePeak
  checkComparison
  checkMaster dir
  checkInvalid dir
  putStrLn "Analysis tests passed"

checkWavFormats :: FilePath -> IO ()
checkWavFormats dir = forM_ [(1, 16, 48000), (1, 24, 44100), (3, 32, 96000)] $ \(format, bits, rate) -> do
  let path = dir </> ("stereo-" ++ show bits ++ ".wav")
      level = 10 ** (-23 / 20)
      reference time _ = level * sin (2 * pi * 997 * time)
  Lazy.writeFile path (makeWav format bits (makePCM rate 2 (rate * 2) reference))
  input <- expectRight =<< readAnalysisWave path
  result <- toJSON <$> expectRight (analyzeWave input Nothing)
  summary <- get "summary" result
  near "BS.1770 997 Hz stereo reference" (-23) 0.05 =<< get "integratedLufs" summary
  near "sample RMS" (-26.0103) 0.01 =<< get "rmsDbfs" summary
  near "997 Hz peak" (-23) 0.25 =<< get "truePeakDbtp" summary
  [first, _, _, _] <- get "windows" result
  near "400 ms momentary" (-23) 0.05 =<< get "momentaryLufs" first
  check "No partial 3 s window" . (== Null) =<< get "shortTermLufs" first
  powers <- get "bandRmsDbfs" first :: IO [Maybe Double]
  let total = sum [10 ** (db / 10) | Just db <- powers]
  near "spectral and time-domain energy agree" (-26.0103) 0.03 (10 * logBase 10 total)

checkIntersamplePeak :: IO ()
checkIntersamplePeak = do
  let rate = 48000
      signal time channel = sign channel * 1.1 * fade time * sin (2 * pi * 12000 * time + pi / 4)
      fade time = min 1 (100 * min time (1 - time))
      sign channel = if channel == 0 then 1 else -1
  result <- toJSON <$> expectRight (analyzeWave (makePCM rate 2 rate signal) Nothing)
  summary <- get "summary" result
  sample <- get @Double "samplePeakDbfs" summary
  estimate <- get "truePeakDbtp" summary
  check "Interpolated peak can exceed 0 dBTP while all samples are below 0 dBFS" (sample < -2 && estimate > 0)
  near "true peak of off-grid sine" (20 * logBase 10 1.1) 0.25 estimate
  stereo <- get "stereo" summary
  near "Opposite polarity" (-1) 1e-9 =<< get "correlation" stereo
  check "Mono sum cancels" . (== Null) =<< get "midRmsDbfs" stereo

checkComparison :: IO ()
checkComparison = do
  let foreground = makePCM 48000 1 48000 $ \time _ -> 0.1 * tone 440 time
      reference = makePCM 44100 2 38587 $ \time _ ->
        0.2 * tone (if time < 0.5 then 440 else 1500) time
      tone hz time = sin (2 * pi * hz * time)
  result <- toJSON <$> expectRight (analyzeWave foreground (Just reference))
  comparison <- get "comparison" result
  [shared, tailWindow] <- get "windows" comparison
  check "Possible masking in a concurrent foreground band" . (== [3 :: Int]) =<< get "possibleMaskingBandIndices" shared
  check "Spectrally disjoint tones do not flag masking" . null =<< (get "possibleMaskingBandIndices" tailWindow :: IO [Int])
  near "Overlap ends at the shorter file" (38587 / 44100) 1e-10 =<< get "endSeconds" tailWindow
  [highlight] <- get "maskingHighlights" comparison
  near "Reference is 6 dB stronger in the shared band" (-6.02) 0.1 =<< get "foregroundMinusReferenceDb" highlight

checkMaster :: FilePath -> IO ()
checkMaster dir = do
  let input = makePCM 44100 1 88201 $ \time _ -> 0.12 * sin (2 * pi * 997 * time)
      path = dir </> "master-雷.wav"
      requested = MasterRequest (-16) (-1)
  output <- masterWave requested input path >>= expectRight
  check "Target reached within tolerance" =<< get "targetReached" (toJSON output)
  after <- get "after" (toJSON output)
  normalized <- readAnalysisWave path >>= expectRight
  near "Target on re-decoded output" (-16) 0.10 =<< get "integratedLufs" after
  check "Preserves mono, odd frame count and the original sample clock"
    (pcmChannels normalized == 1 && pcmFrames normalized == pcmFrames input && pcmSampleRate normalized == pcmSampleRate input)
  let result = toJSON <$> analyzeWave normalized Nothing
  check "After summary agrees with an independent re-read of the WAV" . (== after) =<< (get "summary" =<< expectRight result)
  bytes <- Bytes.readFile path
  check "WAV includes a single mono alignment byte" (Bytes.length bytes == 45 + 3 * pcmFrames input && Bytes.last bytes == 0)
  repeated <- masterWave requested input path
  check "Master refuses an existing path" (isExisting repeated)
  check "Existing contents are preserved on failure" . (== bytes) =<< Bytes.readFile path

  let highCrest = makePCM 48000 1 48000 $ \time _ ->
        if time < 0.02 then 0.7 * sin (2 * pi * 997 * time) else 0.02 * sin (2 * pi * 997 * time)
      racePath = dir </> "peak-limited.wav"
  resultA <- newEmptyMVar
  resultB <- newEmptyMVar
  let compete box = forkIO $ try @IOError (masterWave (MasterRequest (-12) (-1)) highCrest racePath) >>= putMVar box
  _ <- compete resultA
  _ <- compete resultB
  a <- takeMVar resultA >>= expectRight
  b <- takeMVar resultB >>= expectRight
  check "Two writers can publish at most once" (isExisting a /= isExisting b)
  capped <- expectRight (if isExisting a then b else a)
  check "Higher target is visibly peak limited" =<< get "peakLimited" (toJSON capped)
  check "Unattained loudness is reported" . not =<< get "targetReached" (toJSON capped)
  cappedAfter <- get "after" (toJSON capped)
  finalPeak <- get @Double "truePeakDbtp" cappedAfter
  check "Quantized audio stays below the peak ceiling" (finalPeak <= -1 && finalPeak > -1.51)
  _ <- readAnalysisWave racePath >>= expectRight
  pure ()
  where
    isExisting (Left MasterOutputExists{}) = True
    isExisting _ = False

checkInvalid :: FilePath -> IO ()
checkInvalid dir = do
  let badPCM = PCM 48000 2 12 (Samples.replicate 23 (0/0))
      quiet = makePCM 8000 1 3001 (\_ _ -> 0)
      badWave = dir </> "malformed.wav"
      quietPath = dir </> "quiet.wav"
  check "Rejects invalid PCM at the public API" $ case analyzeWave badPCM Nothing of
    Left InvalidAnalysisPCM{} -> True
    _ -> False
  Bytes.writeFile badWave "RIFF\0\0\0\0WAVE"
  decoded <- readAnalysisWave badWave
  check "Rejects malformed WAV data" $ case decoded of
    Left WaveInputInvalid{} -> True
    _ -> False
  check "Rejects a misspelled master request key" $ case eitherDecode @MasterRequest "{\"targetLufs\":-16,\"ceilingDbtp\":-1,\"ceilingDb\":-1}" of
    Left _ -> True
    _ -> False
  invalid <- masterWave (MasterRequest (-70) (-1)) quiet quietPath
  check "Rejects a loudness target at the absolute gate" $ case invalid of
    Left InvalidMasterTarget{} -> True
    _ -> False
  mastered <- toJSON <$> (masterWave (MasterRequest (-16) (-1)) quiet quietPath >>= expectRight)
  before <- get "before" mastered
  check "Sub-400 ms silence has no integrated loudness" . (== Null) =<< get "integratedLufs" before
  near "Silence doesn't receive makeup gain" 0 0 =<< get "appliedGainDb" mastered

makePCM :: Int -> Int -> Int -> (Double -> Int -> Double) -> PCM
makePCM rate channels frames signal = PCM rate channels frames $ Samples.generate (channels * frames) $ \i ->
  let (frame, channel) = i `quotRem` channels
  in realToFrac (signal (fromIntegral frame / fromIntegral rate) channel)

-- Independent RIFF fixture writer covering integer PCM and IEEE float.
makeWav :: Int -> Int -> PCM -> Lazy.ByteString
makeWav format bits PCM{pcmSampleRate, pcmChannels, pcmFrames, pcmSamples} = Builder.toLazyByteString $
  Builder.byteString "RIFF" <> n32 (36 + pcmFrames * align + factSize) <>
  Builder.byteString "WAVEfmt " <> n32 16 <> n16 format <> n16 pcmChannels <>
  n32 pcmSampleRate <> n32 (pcmSampleRate * align) <> n16 align <> n16 bits <> fact <>
  Builder.byteString "data" <> n32 (pcmFrames * align) <> Samples.foldMap writeSample pcmSamples
  where
    align = pcmChannels * (bits `quot` 8)
    n32 = Builder.word32LE . fromIntegral
    n16 = Builder.word16LE . fromIntegral
    factSize = if format == 3 then 12 else 0
    fact = if format == 3 then Builder.byteString "fact" <> n32 4 <> n32 pcmFrames else mempty
    writeSample value
      | format == 3 = Builder.floatLE value
      | bits == 16 = Builder.int16LE (round (value * 32768))
      | otherwise = let code = round (value * 8388608) :: Int32 in
          Builder.word8 (fromIntegral code) <> Builder.word8 (fromIntegral (code `shiftR` 8)) <>
          Builder.word8 (fromIntegral (code `shiftR` 16))

-- JSON assertions exercise the same keys that the score CLI emits.
get :: FromJSON a => Key -> Value -> IO a
get key = expectRight . parseEither (withObject "analysis result" (.: key))

expectRight :: Show e => Either e a -> IO a
expectRight = either (fail . show) pure

check :: String -> Bool -> IO ()
check name condition = unless condition (fail name)

near :: String -> Double -> Double -> Double -> IO ()
near name expected tolerance observed = check
  (name ++ ": expected " ++ show expected ++ " ±" ++ show tolerance ++ ", got " ++ show observed)
  (abs (expected - observed) <= tolerance)
