{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Analysis
  ( AnalysisReport, AnalysisError(..), analysisErrors, readAnalysisWave, analyzeWave
  , MasterRequest(..), MasterReport, masterRequestSchema, masterWave
  ) where

import Aya.Analysis.Loudness
import Aya.Analysis.Spectrum
import Aya.Audio.Types (AudioError(..), PCM(..))
import Aya.Audio.Wave (decodeWave, quantizePCM24, writePCM24BlockChannels, writeWaveHeaderAtRate)
import Aya.Project (DomainError, problem)
import Control.Concurrent (rtsSupportsBoundThreads, runInBoundThread)
import Control.Exception (IOException, bracket, catch, finally, try)
import Control.Monad (forM_, unless, when)
import Data.Aeson (FromJSON(..), ToJSON(..), Value(..), object, withObject, (.:), (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Pair)
import qualified Data.ByteString as Bytes
import Data.Int (Int32)
import Data.List (sortOn)
import Data.Maybe (catMaybes)
import Data.Ord (Down(..))
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector.Storable as Samples
import qualified Data.Vector.Unboxed as Vector
import Data.Word (Word32)
import Foreign (advancePtr, allocaBytes)
import Foreign.C.String (CWString, withCWString)
import System.Directory (doesPathExist, makeAbsolute, removeFile)
import System.FilePath (takeDirectory)
import System.IO (Handle, IOMode(ReadMode), hClose, hFileSize, openBinaryTempFile, withBinaryFile)
import System.IO.Error (isDoesNotExistError)

data AnalysisError
  = WaveInputTooLarge !FilePath
  | WaveInputInvalid !FilePath !Text
  | InvalidAnalysisPCM !Text
  | InvalidMasterTarget !Double
  | InvalidMasterCeiling !Double
  | MasterOutputExists !FilePath
  | MasterPeakCheckFailed !Double
  | AnalysisFileError !FilePath !Text
  deriving (Eq, Show)

analysisErrors :: AnalysisError -> [DomainError]
analysisErrors failure = case failure of
  WaveInputTooLarge path -> problem (Text.pack path) "waveTooLarge" "WAV exceeds the 256 MiB input limit. Split the file to analyze it."
  WaveInputInvalid path message -> problem (Text.pack path) "invalidWave" message
  InvalidAnalysisPCM role -> problem role "invalidPCM" "Expected finite mono/stereo PCM with full frames, a rate in 8000..384000 Hz and samples in [-8, 8]."
  InvalidMasterTarget _ -> problem "targetLufs" "outOfRange" "The target must be finite and above the BS.1770 absolute gate at -70 LUFS."
  InvalidMasterCeiling _ -> problem "ceilingDbtp" "outOfRange" "The ceiling must be finite and at most 0 dBTP."
  MasterOutputExists path -> problem (Text.pack path) "outputExists" "Choose a new path for the mastered WAV."
  MasterPeakCheckFailed measured -> problem "ceilingDbtp" "peakCheckFailed"
    ("Quantized PCM measured " <> Text.pack (show measured) <> " dBTP and exceeded the requested ceiling.")
  AnalysisFileError path message -> problem (Text.pack path) "fileIO" message

readAnalysisWave :: FilePath -> IO (Either AnalysisError PCM)
readAnalysisWave path = fileErrors path $ withBinaryFile path ReadMode $ \handle -> do
  size <- hFileSize handle
  if size > 256 * 1024 * 1024 then pure (Left (WaveInputTooLarge path)) else do
    bytes <- Bytes.hGet handle (fromIntegral size)
    case decodeWave bytes of
      Left (AudioError message) -> pure (Left (WaveInputInvalid path message))
      Right pcm -> pure (Right pcm)

fileErrors :: FilePath -> IO (Either AnalysisError a) -> IO (Either AnalysisError a)
fileErrors path action = do
  outcome <- try @IOException action
  pure (either (Left . AnalysisFileError path . Text.pack . show) id outcome)

validatePCM :: Text -> PCM -> Either AnalysisError ()
validatePCM role PCM{pcmSampleRate, pcmChannels, pcmFrames, pcmSamples} =
  unless (pcmSampleRate >= 8000 && pcmSampleRate <= 384000
       && (pcmChannels == 1 || pcmChannels == 2) && pcmFrames > 0
       && Samples.length pcmSamples `quotRem` pcmChannels == (pcmFrames, 0)
       && Samples.all (\sample -> abs sample <= 8) pcmSamples)
    (Left (InvalidAnalysisPCM role))

data Channel = Channel
  { minimumSample :: !Double
  , maximumSample :: !Double
  , sumSamples :: !Double
  , sumSquares :: !Double
  , nearFullScale :: !Int
  }

data Signal = Signal
  { signalFrames :: !Int
  , leftChannel :: !Channel
  , rightChannel :: !Channel
  , crossProduct :: !Double
  }

emptyChannel :: Channel
emptyChannel = Channel (1/0) (-1/0) 0 0 0

emptySignal :: Signal
emptySignal = Signal 0 emptyChannel emptyChannel 0

signalStats :: PCM -> Int -> Int -> Signal
signalStats PCM{pcmChannels, pcmSamples} start end = scan start emptyChannel emptyChannel 0
  where
    scan !frame !left !right !cross
      | frame == end = Signal (end - start) left right cross
      | pcmChannels == 1 = scan (frame + 1) (add left (sample frame)) right cross
      | otherwise =
          let l = sample (2 * frame)
              r = sample (2 * frame + 1)
          in scan (frame + 1) (add left l) (add right r) (cross + l * r)
    sample index = realToFrac (Samples.unsafeIndex pcmSamples index)
    add (Channel lo hi total squares near) x = Channel
      (min lo x) (max hi x) (total + x) (squares + x * x)
      (if abs x >= 0.999 then near + 1 else near)

combineSignal :: Signal -> Signal -> Signal
combineSignal (Signal f1 l1 r1 x1) (Signal f2 l2 r2 x2) =
  Signal (f1 + f2) (combine l1 l2) (combine r1 r2) (x1 + x2)
  where
    combine (Channel lo1 hi1 sum1 e1 near1) (Channel lo2 hi2 sum2 e2 near2) =
      Channel (min lo1 lo2) (max hi1 hi2) (sum1 + sum2) (e1 + e2) (near1 + near2)

samplePeak :: Signal -> Double
samplePeak Signal{leftChannel, rightChannel} = max (peak leftChannel) (peak rightChannel)
  where peak channel = max (negate (minimumSample channel)) (maximumSample channel)

signalFields :: Int -> Signal -> [Pair]
signalFields channels Signal{signalFrames, leftChannel, rightChannel, crossProduct} =
  [ "rmsDbfs" .= powerDb ((leftPower + rightPower) / fromIntegral channels)
  , "nearFullScaleSamples" .= (nearFullScale leftChannel + nearFullScale rightChannel)
  , "waveform" .= map channelJSON (take channels [leftChannel, rightChannel])
  , "stereo" .= if channels == 1 then Null else stereo
  ]
  where
    frames = fromIntegral signalFrames
    leftPower = sumSquares leftChannel / frames
    rightPower = sumSquares rightChannel / frames
    meanLeft = sumSamples leftChannel / frames
    meanRight = sumSamples rightChannel / frames
    cross = crossProduct / frames
    normalizer = sqrt (max 0 (leftPower - meanLeft * meanLeft) * max 0 (rightPower - meanRight * meanRight))
    midPower = (leftPower + rightPower + 2 * cross) / 4
    sidePower = (leftPower + rightPower - 2 * cross) / 4
    stereo = object
      [ "correlation" .= if normalizer > 0 then Just (max (-1) (min 1 ((cross - meanLeft * meanRight) / normalizer))) else Nothing
      , "midRmsDbfs" .= powerDb midPower
      , "sideRmsDbfs" .= powerDb sidePower
      , "monoFoldDeltaDb" .= (subtract <$> powerDb ((leftPower + rightPower) / 2) <*> powerDb midPower)
      , "balanceDbRightMinusLeft" .= (subtract <$> powerDb leftPower <*> powerDb rightPower)
      ]
    channelJSON channel = object
      [ "min" .= minimumSample channel, "max" .= maximumSample channel
      , "dcOffset" .= (sumSamples channel / frames), "rmsDbfs" .= powerDb (sumSquares channel / frames)
      ]

data Levels = Levels !Signal !Loudness !Peak

summarize :: PCM -> Levels -> Value
summarize pcm (Levels signal loudness peak) = object $
  [ "frames" .= pcmFrames pcm, "sampleRate" .= pcmSampleRate pcm, "channels" .= pcmChannels pcm
  , "durationSeconds" .= duration pcm, "integratedLufs" .= integratedAtGain loudness 0
  , "samplePeakDbfs" .= amplitudeDb (samplePeak signal), "truePeakDbtp" .= amplitudeDb (peakAmplitude peak)
  , "truePeakAtSeconds" .= (const (peakFrame peak / fromIntegral (pcmSampleRate pcm)) <$> amplitudeDb (peakAmplitude peak))
  , "truePeakChannel" .= (const (peakChannel peak + 1) <$> amplitudeDb (peakAmplitude peak))
  ] ++ signalFields (pcmChannels pcm) signal

duration :: PCM -> Double
duration pcm = fromIntegral (pcmFrames pcm) / fromIntegral (pcmSampleRate pcm)

levels :: PCM -> Signal -> Levels
levels pcm signal = Levels signal (measureLoudness pcm) (measureTruePeak pcm)

wholeSignal :: PCM -> Signal
wholeSignal pcm = foldl' combineSignal emptySignal
  [ signalStats pcm start end | (_, start, end) <- windowSpans pcm ]

data Window = Window
  { windowIndex :: !Int
  , windowStart :: !Int
  , windowEnd :: !Int
  , windowSignal :: !Signal
  , windowPower :: !(Vector.Vector Double)
  }

windowSpans :: PCM -> [(Int, Int, Int)]
windowSpans pcm = takeWhile (\(_, start, _) -> start < total)
  [ (index, at index, min total (at (index + 1))) | index <- [0..] ]
  where
    total = pcmFrames pcm
    at index = frameAtTenth (pcmSampleRate pcm) (index * 5)

signalWindows :: Spectrum -> PCM -> [Window]
signalWindows spectrum pcm = map make (windowSpans pcm)
  where
    make (index, start, end) = Window index start end (signalStats pcm start end) (bandPowers spectrum pcm start end)

windowJSON :: Spectrum -> PCM -> Loudness -> Window -> Value
windowJSON spectrum pcm loudness Window{windowIndex, windowStart, windowEnd, windowSignal, windowPower} = object $
  [ "startFrame" .= windowStart, "endFrame" .= windowEnd
  , "startSeconds" .= seconds windowStart, "endSeconds" .= seconds windowEnd
  , "bandRmsDbfs" .= bandLevels spectrum windowPower
  , "samplePeakDbfs" .= amplitudeDb (samplePeak windowSignal)
  , "momentaryLufs" .= atEnd 4, "shortTermLufs" .= atEnd 30
  ] ++ signalFields (pcmChannels pcm) windowSignal
  where
    rate = pcmSampleRate pcm
    seconds frame = fromIntegral frame / fromIntegral rate :: Double
    endTenth = (windowIndex + 1) * 5
    atEnd width
      | frameAtTenth rate endTenth == windowEnd = loudnessAt loudness endTenth width
      | otherwise = Nothing

data AnalysisReport = AnalysisReport !Value ![Maybe Double] ![Value] !(Maybe Value) ![Value]

instance ToJSON AnalysisReport where
  toJSON (AnalysisReport summary spectrum windows comparison findings) = object
    [ "version" .= (1 :: Int), "summary" .= summary, "windowSeconds" .= (0.5 :: Double)
    , "loudnessMethod" .= ("ITU-R BS.1770-5 mono/stereo" :: Text)
    , "truePeakMethod" .= ("BS.1770-5 Annex 2 ×4 estimate, with original samples" :: Text)
    , "bands" .= [ object ["lowHz" .= lowHz band, "highHz" .= highHz band] | band <- analysisBands ]
    , "bandRmsDbfs" .= spectrum, "windows" .= windows, "comparison" .= comparison, "findings" .= findings
    ]

analyzeWave :: PCM -> Maybe PCM -> Either AnalysisError AnalysisReport
analyzeWave pcm reference = do
  validatePCM "input" pcm
  mapM_ (validatePCM "reference") reference
  let spectrum = prepareSpectrum (pcmSampleRate pcm)
      windows = signalWindows spectrum pcm
      (summarySignal, totalBandEnergy) = foldl' accumulate (emptySignal, Vector.replicate (length analysisBands) 0) windows
      measured@(Levels _ loudness peak) = levels pcm summarySignal
      comparison = compareWaves spectrum pcm windows <$> reference
      meanBandPower = Vector.map (/ fromIntegral (pcmFrames pcm)) totalBandEnergy
  pure (AnalysisReport (summarize pcm measured) (bandLevels spectrum meanBandPower) (map (windowJSON spectrum pcm loudness) windows)
        comparison (signalFindings pcm summarySignal loudness peak))
  where
    accumulate (!signal, !energies) window =
      let frames = fromIntegral (windowEnd window - windowStart window)
      in (combineSignal signal (windowSignal window), Vector.zipWith (\old power -> old + frames * power) energies (windowPower window))

signalFindings :: PCM -> Signal -> Loudness -> Peak -> [Value]
signalFindings pcm signal loudness peak =
  [ finding "truePeakAboveFullScale" "Audition the indicated peak and lower the input level before encoding."
    ["atSeconds" .= (peakFrame peak / fromIntegral (pcmSampleRate pcm))]
  | peakAmplitude peak > 1 ] ++
  [ finding "nearFullScale" "Inspect waveform windows with near-full-scale samples for clipping."
    ["sampleCount" .= count] | let count = nearFullScale (leftChannel signal) + nearFullScale (rightChannel signal), count > 0 ] ++
  [ finding "integratedUnavailable" "Use waveform and peak readings when there are no complete 400 ms blocks above the absolute gate."
    [] | integratedAtGain loudness 0 == Nothing ] ++
  [ finding "monoFoldLoss" "Audition the mix in mono and inspect stereo correlation in the affected windows."
    ["monoFoldDeltaDb" .= powerDb (mid / power)]
  | pcmChannels pcm == 2, power / fromIntegral (signalFrames signal) > 10 ** (-65 / 10), mid <= power / 4 ]
  where
    energy = sumSquares (leftChannel signal) + sumSquares (rightChannel signal)
    power = energy / 2
    mid = (energy + 2 * crossProduct signal) / 4

finding :: Text -> Text -> [Pair] -> Value
finding code action fields = object (["code" .= code, "action" .= action] ++ fields)

data OverlapWindow = OverlapWindow !Double !Double ![Maybe Double] ![Maybe Double] ![MaskingClue]
data MaskingClue = MaskingClue !Int !Double !Double !Double

compareWaves :: Spectrum -> PCM -> [Window] -> PCM -> Value
compareWaves foregroundSpectrum foreground windows reference = object
  [ "alignment" .= ("timeZero" :: Text), "comparedDurationSeconds" .= sharedDuration
  , "referenceSummary" .= summarize reference (levels reference (wholeSignal reference))
  , "windows" .= map overlapJSON overlaps
  , "maskingHighlights" .= take 12 (map snd (sortOn (Down . fst) highlights))
  ]
  where
    referenceSpectrum = prepareSpectrum (pcmSampleRate reference)
    sharedDuration = min (duration foreground) (duration reference)
    rateF = pcmSampleRate foreground
    rateR = pcmSampleRate reference
    sharedFramesF = min (pcmFrames foreground) (rescaleFrames rateR rateF (pcmFrames reference))
    sharedFramesR = min (pcmFrames reference) (rescaleFrames rateF rateR (pcmFrames foreground))
    rescaleFrames sourceRate targetRate frames = (2 * frames * targetRate + sourceRate) `quot` (2 * sourceRate)
    overlaps = catMaybes (map compareWindow windows)
    compareWindow window
      | endForeground <= windowStart window || endReference <= startReference = Nothing
      | otherwise = Just (OverlapWindow start end fLevels rLevels (maskingClues fLevels rLevels))
      where
        index = windowIndex window
        start = fromIntegral index / 2
        end = min sharedDuration (start + 0.5)
        endForeground = min (windowEnd window) sharedFramesF
        startReference = frameAtTenth rateR (index * 5)
        endReference = min sharedFramesR (frameAtTenth rateR ((index + 1) * 5))
        fPowers = if endForeground == windowEnd window then windowPower window
                  else bandPowers foregroundSpectrum foreground (windowStart window) endForeground
        fLevels = bandLevels foregroundSpectrum fPowers
        rLevels = bandLevels referenceSpectrum (bandPowers referenceSpectrum reference startReference endReference)
    highlights =
      [ (rank, finding "possibleBandMasking" "Audition both stems here. Try reducing the reference level or carving this band during this interval."
          ["startSeconds" .= start, "endSeconds" .= end, "bandIndex" .= band,
           "foregroundRmsDbfs" .= f, "referenceRmsDbfs" .= r, "foregroundMinusReferenceDb" .= (f - r)])
      | OverlapWindow start end _ _ (MaskingClue band f r rank : _) <- overlaps ]

overlapJSON :: OverlapWindow -> Value
overlapJSON (OverlapWindow start end foreground reference clues) = object
  [ "startSeconds" .= start, "endSeconds" .= end
  , "foregroundBandRmsDbfs" .= foreground, "referenceBandRmsDbfs" .= reference
  , "foregroundMinusReferenceDb" .= zipWith (\f r -> (-) <$> f <*> r) foreground reference
  , "possibleMaskingBandIndices" .= [ band | MaskingClue band _ _ _ <- clues ]
  ]

maskingClues :: [Maybe Double] -> [Maybe Double] -> [MaskingClue]
maskingClues foreground reference = sortOn severity
  [ MaskingClue band f r (min 24 (r - f) + f - strongest)
  | (band, Just f, Just r) <- zip3 [0..] foreground reference
  , f >= -65, f >= strongest - 12, r >= f - 3 ]
  where
    strongest = foldl' max (-65) (catMaybes foreground)
    severity (MaskingClue _ _ _ rank) = Down rank

data MasterRequest = MasterRequest
  { masterTargetLufs :: !Double
  , masterCeilingDbtp :: !Double
  } deriving (Eq, Show)

instance FromJSON MasterRequest where
  parseJSON = withObject "master request" $ \fields -> do
    unless (all (`elem` ["targetLufs", "ceilingDbtp"]) (KeyMap.keys fields))
      (fail "Master request accepts targetLufs and ceilingDbtp")
    MasterRequest <$> fields .: "targetLufs" <*> fields .: "ceilingDbtp"

masterRequestSchema :: Value
masterRequestSchema = object
  [ "type" .= ("object" :: Text), "additionalProperties" .= False
  , "required" .= (["targetLufs", "ceilingDbtp"] :: [Text])
  , "properties" .= object
    [ "targetLufs" .= object ["type" .= ("number" :: Text), "exclusiveMinimum" .= (-70 :: Int)]
    , "ceilingDbtp" .= object ["type" .= ("number" :: Text), "maximum" .= (0 :: Int)]
    ]
  ]

data MasterReport = MasterReport
  { reportPath :: !FilePath
  , reportRequest :: !MasterRequest
  , reportGain :: !Double
  , reportPeakLimited :: !Bool
  , reportReached :: !Bool
  , reportBefore :: !Value
  , reportAfter :: !Value
  }

instance ToJSON MasterReport where
  toJSON MasterReport{reportPath, reportRequest, reportGain, reportPeakLimited, reportReached, reportBefore, reportAfter} = object
    [ "version" .= (1 :: Int), "path" .= reportPath, "encoding" .= ("pcm24" :: Text)
    , "targetLufs" .= masterTargetLufs reportRequest, "ceilingDbtp" .= masterCeilingDbtp reportRequest
    , "appliedGainDb" .= amplitudeDb reportGain, "appliedGainLinear" .= reportGain
    , "targetReached" .= reportReached, "peakLimited" .= reportPeakLimited, "peakMarginDb" .= peakMarginDb
    , "before" .= reportBefore, "after" .= reportAfter
    ]

masterWave :: MasterRequest -> PCM -> FilePath -> IO (Either AnalysisError MasterReport)
masterWave request pcm path = case validateMaster request >> validatePCM "input" pcm of
  Left failure -> pure (Left failure)
  Right () -> fileErrors path $ do
    output <- makeAbsolute path
    exists <- doesPathExist output
    if exists then pure (Left (MasterOutputExists path)) else do
      let before@(Levels _ loudness inputPeak) = levels pcm (wholeSignal pcm)
          (gain, limited) = masterGain request loudness inputPeak
          adjusted = quantizedGain gain pcm
          after@(Levels _ finalLoudness finalPeak) = levels adjusted (wholeSignal adjusted)
          reached = maybe False (\lufs -> abs (lufs - masterTargetLufs request) <= 0.1) (integratedAtGain finalLoudness 0)
      case amplitudeDb (peakAmplitude finalPeak) of
        Just db | db > masterCeilingDbtp request -> pure (Left (MasterPeakCheckFailed db))
        _ -> do
          published <- writeNewMaster output adjusted
          pure $ if published
            then Right (MasterReport path request gain limited reached (summarize pcm before) (summarize adjusted after))
            else Left (MasterOutputExists path)

validateMaster :: MasterRequest -> Either AnalysisError ()
validateMaster MasterRequest{masterTargetLufs = target, masterCeilingDbtp = limit} = do
  unless (finite target && target > -70) (Left (InvalidMasterTarget target))
  unless (finite limit && limit <= 0) (Left (InvalidMasterCeiling limit))
  where finite x = not (isNaN x || isInfinite x)

peakMarginDb :: Double
peakMarginDb = 0.5

masterGain :: MasterRequest -> Loudness -> Peak -> (Double, Bool)
masterGain request loudness peak = case integratedAtGain loudness 0 of
  Nothing -> (min 1 peakLimitFactor, peakLimitFactor < 1)
  Just before ->
    let wanted = masterTargetLufs request - before
        start = min wanted peakLimitDb
        gainDb = refine (8 :: Int) start start
        limited = gainDb == peakLimitDb && maybe True (< masterTargetLufs request - 0.01) (reading gainDb)
    in (10 ** (gainDb / 20), limited)
  where
    marginLevel = 10 ** ((masterCeilingDbtp request - peakMarginDb) / 20)
    peakBudget = max 0 (marginLevel - 2 / pcm24Scale)
    peakLimitFactor = if peakAmplitude peak == 0 then 1/0 else peakBudget / peakAmplitude peak
    peakLimitDb = 20 * logBase 10 peakLimitFactor

    reading = integratedAtGain loudness
    distance gain = maybe (1/0) (abs . subtract (masterTargetLufs request)) (reading gain)
    refine attempts lastGain best
      | attempts == 0 || distance best <= 0.01 = best
      | otherwise = case reading lastGain of
          Nothing -> best
          Just current ->
            let next = min peakLimitDb (lastGain + (masterTargetLufs request - current))
                bestNext = if distance next < distance best then next else best
            in if next == lastGain then best else refine (attempts - 1) next bestNext

pcm24Scale :: Double
pcm24Scale = 8388608

quantizedGain :: Double -> PCM -> PCM
quantizedGain gain pcm = pcm{pcmSamples = Samples.map amplify (pcmSamples pcm)}
  where amplify sample = fromIntegral (quantizePCM24 (realToFrac (realToFrac sample * gain))) / realToFrac pcm24Scale

-- Same-directory publication leaves a racing destination untouched on Windows.
-- The temp path is cleaned on failure, cancellation and after a successful move.
writeNewMaster :: FilePath -> PCM -> IO Bool
writeNewMaster output pcm = bracket makeTemp cleanup $ \(temp, handle) -> do
  writePCM handle pcm
  hClose handle
  promote temp output
  where
    makeTemp = openBinaryTempFile (takeDirectory output) ".aya-master.wav.tmp"
    cleanup (temp, handle) = hClose handle `finally` (removeFile temp `catch` ignoreMissing)
    ignoreMissing e = unless (isDoesNotExistError e) (ioError e)

writePCM :: Handle -> PCM -> IO ()
writePCM handle pcm = do
  writeWaveHeaderAtRate handle (pcmSampleRate pcm) channels (fromIntegral frames)
  Samples.unsafeWith (pcmSamples pcm) $ \input -> allocaBytes (block * channels * 3) $ \buffer ->
    forM_ [0, block .. frames - 1] $ \frame ->
      writePCM24BlockChannels handle channels (input `advancePtr` (frame * channels)) buffer (min block (frames - frame))
  when (odd (frames * channels)) (Bytes.hPut handle "\0")
  where
    frames = pcmFrames pcm
    channels = pcmChannels pcm
    block = 4096

promote :: FilePath -> FilePath -> IO Bool
promote source output = onCallingThread $
  withCWString source $ \from -> withCWString output $ \to -> do
    moved <- moveFileExclusive from to 0
    if moved /= 0 then pure True else do
      code <- getLastWin32Error
      if code == 80 || code == 183 then pure False else
        ioError (userError ("Could not publish PCM24 WAV (Win32 error " ++ show code ++ ")"))
  where onCallingThread = if rtsSupportsBoundThreads then runInBoundThread else id

foreign import ccall unsafe "MoveFileExW" moveFileExclusive :: CWString -> CWString -> Word32 -> IO Int32
foreign import ccall unsafe "GetLastError" getLastWin32Error :: IO Word32
