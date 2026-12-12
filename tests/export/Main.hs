{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import qualified Aya.Audio as Audio
import qualified Aya.Audio.Mix as Mix
import Aya.Compile (compileProject)
import qualified Aya.Conductor as Clock
import Aya.EnginePlan (toAudioPlan)
import Aya.Export (ExportRequest, defaultExport, estimateExport, exportBundle)
import Aya.Project
import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, takeMVar)
import Control.Monad (forM_, unless, when)
import Data.Aeson (FromJSON, Key, Value, decodeFileStrict', eitherDecode, encode, (.:), (.:?), withObject)
import Data.Aeson.Types (parseEither)
import qualified Data.Binary.Get as G
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.Either (isLeft, isRight)
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as Map
import Data.Ratio ((%))
import Data.Text (Text)
import qualified Data.Vector.Storable as V
import Data.Word (Word32)
import GHC.Float (castWord32ToFloat)
import System.Directory (createDirectory, doesPathExist, listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

main :: IO ()
main = withSystemTempDirectory "aya-export-tests" $ \scratch -> do
  compilation <- must (compileProject music)
  plan <- must (toAudioPlan compilation)
  full <- request "{\"format\":\"float32\",\"targets\":[{\"kind\":\"master\"},{\"kind\":\"tracks\"},{\"kind\":\"buses\"}]}"
  let save name requestSpec = mustIO (exportBundle (scratch </> name) compilation plan requestSpec)
      stems = ["master.wav", "track-001.wav", "track-002.wav", "bus-001.wav"]
      wav directory name = readWave (scratch </> directory </> name)
  assert "default request equals encoded/decoded default" (eitherDecode (encode defaultExport) == Right defaultExport)
  assert "typo rejected" (isLeft (eitherDecode "{\"foramt\":\"pcm16\"}" :: Either String ExportRequest))
  assert "null typo rejected" (isLeft (eitherDecode "{\"range\":null}" :: Either String ExportRequest))
  fullReport <- save "full" full
  persisted <- decodeFileStrict' (scratch </> "full" </> "manifest.json")
  assert "API and manifest agree" (persisted == Just fullReport)
  (work, bytes) <- must (estimateExport compilation plan full)
  waves <- traverse (wav "full") stems
  assert "estimate includes preroll and exact serialized bytes" $
    work == toInteger (Audio.renderLength plan) && bytes == sum (map (toInteger . totalBytes) waves)

  preview <- request "{\"mode\":\"range\",\"format\":\"float32\",\"range\":{\"unit\":\"beats\",\"start\":1,\"end\":2},\"context\":{\"beforeFrames\":4000,\"afterFrames\":2400},\"targets\":[{\"kind\":\"master\"},{\"kind\":\"tracks\"},{\"kind\":\"buses\"},{\"kind\":\"track\",\"id\":\"left\"}],\"markers\":[{\"id\":\"action\",\"time\":{\"unit\":\"seconds\",\"value\":1.2}},{\"id\":\"boundary\",\"time\":{\"unit\":\"frames\",\"value\":58400}},{\"id\":\"fraction\",\"time\":{\"unit\":\"beats\",\"value\":\"7/6\"}}]}"
  report <- save "区間 preview" preview
  selection <- field "selection" report
  assertField "startFrame" (24000 :: Int) selection
  assertField "endFrameExclusive" (56000 :: Int) selection
  assertField "startOffsetFrame" (4000 :: Int) selection
  assertField "endOffsetFrameExclusive" (36000 :: Int) selection
  files <- field "files" report
  assert "overlapping group and track target deduplicated" (length (files :: [Value]) == 4)
  markers <- field "markers" report
  forM_ [("origin", 0, False), ("action", 57600, True), ("boundary", 58400, False), ("fraction", 29333, True)] $
    \(ident, expected, inside) -> do
      entry <- findEntry "id" ident markers
      assertField "frame" (expected :: Int) entry
      assertField "offsetFrame" (expected - 20000) entry
      assertField "inFile" inside entry
  forM_ (zip stems waves) $ \(name, whole) -> do
    section <- wav "区間 preview" name
    assert "range is a byte-identical slice of entire DSP history" $
      chunk "data" section == BS.take (38400 * 8) (BS.drop (20000 * 8) (chunk "data" whole))
    assert "WAVE floats carry an accurate fact chunk" (getWords (chunk "fact" section) == [38400])
    assert "WAVE cues locate the exact same frames as manifest" $
      cueOffsets (chunk "cue " section) == [8000, 9333, 37600]
  [left, right, bus] <- traverse (fmap samples32 . wav "区間 preview") (drop 1 stems)
  let peaks = (channelPeak 0 left, channelPeak 1 left, channelPeak 0 right, channelPeak 1 right)
      (leftDry, leftEcho, rightEcho, rightDry) = peaks
  assert ("panned stems keep their quieter cross-channel delay: " ++ show peaks) $
    leftEcho > 0 && leftDry > max 0.005 (4 * leftEcho) &&
    rightEcho > 0 && rightDry > max 0.005 (4 * rightEcho)
  assert "unity bus receives the left track signal" (bus == left)

  -- Do not assume that wet solo tracks sum to the master. Check intermediate
  -- arrangements against projects that actually have the other track muted.
  let driven = music { projectMixer = (projectMixer music)
        { Mix.mixMaster = [Mix.Insert Nothing False (Mix.Saturator 30 1)] } }
      mixOf score = do
        c <- must (compileProject score)
        p <- must (toAudioPlan c)
        pure (c,p)
      oneTrack tid = driven { projectTracks =
        [t {trackMute = trackId t /= Id tid} | t <- projectTracks driven] }
      saveTake score directory settings = do
        (c,p) <- mixOf score
        _ <- mustIO (exportBundle (scratch </> directory) c p settings)
        samples32 <$> wav directory "master.wav"
      distance a b = V.maximum (V.map abs (V.zipWith (-) a b))
  layers <- request "{\"format\":\"float32\",\"layers\":[{\"id\":\"pluck\",\"tracks\":[\"left\"]},{\"id\":\"bell\",\"tracks\":[\"right\"]}]}"
  assert "layer request round trips" (eitherDecode (encode layers) == Right layers)
  (states, drivenPlan) <- mixOf driven
  (layerCost, layerBytes) <- must (estimateExport states drivenPlan layers)
  layered <- saveTake driven "levels" layers
  onlyLeft <- saveTake (oneTrack "left") "solo-a" full
  onlyRight <- saveTake (oneTrack "right") "solo-b" full
  levelFiles <- traverse (wav "levels") ["master.wav","base.wav","layer-001.wav","layer-002.wav"]
  assert "layer cost includes each master pass and delivered file" $
    layerCost == 3 * toInteger (Audio.renderLength drivenPlan) &&
      layerBytes == sum (map (toInteger . totalBytes) levelFiles)
  [_,floorMix,firstLayer,secondLayer] <- pure (map samples32 levelFiles)
  assert "both entry groups start muted" (V.all (== 0) floorMix)
  assert "first prefix equals a separately muted arrangement" (firstLayer == onlyLeft)
  assert "the nonlinear mix actually differs from a sum of solo renders" $
    distance layered (V.zipWith (+) onlyLeft onlyRight) > 1e-4
  assert "ordered layers reconstruct the driven master" $
    distance layered (V.zipWith (+) firstLayer secondLayer) <= 2e-7
  foldedLayers <- request "{\"mode\":\"loop\",\"format\":\"float32\",\"range\":{\"unit\":\"frames\",\"start\":22000,\"end\":29241},\"loopTail\":{\"frames\":21500},\"layers\":[{\"id\":\"bell\",\"tracks\":[\"right\"]}]}"
  loopMaster <- saveTake driven "folded-levels" foldedLayers
  [loopBase,loopAdd] <- traverse (fmap samples32 . wav "folded-levels") ["base.wav","layer-001.wav"]
  assert "unlisted track in base and multi-wrap reconstruction" $
    V.any (/= 0) loopBase && V.any (/= 0) loopAdd &&
      distance loopMaster (V.zipWith (+) loopBase loopAdd) <= 2e-7

  -- The release crossing the loop end must continue while the later onset is
  -- absent. Compute a separate reference by folding decoded full-length files.
  let noFuture = plan { Audio.planNotes = filter ((< 28000) . Audio.noteStartFrame) (Audio.planNotes plan) }
  _ <- mustIO (exportBundle (scratch </> "reference-tail") compilation noFuture full)
  forM_ [(12000, 28631, 240, "large-loop"), (27500, 9077, 120, "many-wraps")] $
    \(start, tailLength, fade, folder) -> do
      let stop = 28000 :: Int
          period = stop - start
      loopRequest <- request $ LBS.fromStrict $ BS.concat
        ["{\"mode\":\"loop\",\"format\":\"float32\",\"range\":{\"unit\":\"frames\",\"start\":", number start,
         ",\"end\":28000},\"loopTail\":{\"frames\":", number tailLength, ",\"fadeFrames\":", number fade,
         "},\"targets\":[{\"kind\":\"master\"},{\"kind\":\"tracks\"},{\"kind\":\"buses\"}]}" ]
      loopReport <- save folder loopRequest
      loopInfo <- field "loop" loopReport
      assertField "endOffsetFrameExclusive" period loopInfo
      assertField "tailFrames" tailLength loopInfo
      forM_ (zip stems waves) $ \(name, whole) -> do
        loopWave <- wav folder name
        tailWave <- wav "reference-tail" name
        let original = samples32 whole
            isolated = samples32 tailWave
            out = samples32 loopWave
            base = V.map realToFrac (V.slice (start * 2) (period * 2) original) :: V.Vector Double
            add x = ((x `rem` (period * 2)), realToFrac (isolated V.! (2 * stop + x)) *
              min 1 (fromIntegral (tailLength - 1 - x `quot` 2) / fromIntegral fade))
            expected = V.map realToFrac (V.accum (+) base (map add [0 .. tailLength * 2 - 1]))
        assert "loop length is preserved across multiple wraps" (V.length out == 2 * period)
        assert "tail folding matches independent summation" (V.maximum (V.zipWith (\a b -> abs (a-b)) out expected) <= 2e-7)
        assert "smpl loop end is inclusive" (drop 9 (getWords (chunk "smpl" loopWave)) == [0, 0, 0, period - 1, 0, 0])
        when (name == "track-002.wav") $
          assert "fixture really excludes onset at loop end" $
            V.maximum (V.map abs (V.zipWith (-) (V.slice (stop * 2) 5000 original) (V.slice (stop * 2) 5000 isolated))) > 0.005

  hot <- request "{\"mode\":\"range\",\"format\":\"pcm16\",\"range\":{\"unit\":\"frames\",\"start\":0,\"end\":24000}}"
  let hotPlan = plan { Audio.planMasterGain = 2
        , Audio.planTracks = map (\track -> track {Audio.trackGain = 4}) (Audio.planTracks plan)
        , Audio.planNotes = [note {Audio.noteId = Audio.noteId note <> suffix} |
            note <- Audio.planNotes plan, suffix <- ["-a", "-b", "-c", "-d", "-e", "-f"]]
        }
  hotReport <- mustIO (exportBundle (scratch </> "hot") compilation hotPlan hot)
  file <- field "files" hotReport >>= findEntry "name" "master.wav"
  peak <- field "samplePeak" file
  clipped <- field "clippedSamples" file
  assert "PCM16 overload measured before saturation" ((peak :: Double) > 1 && (clipped :: Int) > 0)
  assertField "overFullScaleSamples" clipped file
  decoded <- BS.readFile (scratch </> "hot" </> "master.wav") >>= must . Audio.decodeWave
  assert "existing decoder reads saturated PCM16" $
    Audio.pcmChannels decoded == 2 && Audio.pcmFrames decoded == 24000 && Audio.pcmSampleRate decoded == 48000 &&
    V.maximum (V.map abs (Audio.pcmSamples decoded)) <= 1

  let quietPlan = plan {Audio.planSilenceFrame = Just 28500}
  _ <- mustIO (exportBundle (scratch </> "hard-silence") compilation quietPlan full)
  endSilent <- samples32 <$> wav "hard-silence" "master.wav"
  assert "sample-accurate project silence survives export" $
    V.any ((> 0.005) . abs) (V.take 57000 endSilent) && V.all (== 0) (V.drop 57000 endSilent)

  let legacyProject = music {projectMixer = Mix.defaultMixer, projectConductor = Clock.emptyConductor}
  legacyCompiled <- must (compileProject legacyProject)
  legacyPlan <- must (toAudioPlan legacyCompiled)
  _ <- mustIO (Audio.renderWav (scratch </> "legacy.wav") legacyPlan Nothing)
  _ <- mustIO (exportBundle (scratch </> "pcm24") legacyCompiled legacyPlan defaultExport)
  old <- readWave (scratch </> "legacy.wav")
  new <- wav "pcm24" "master.wav"
  assert "default PCM24 payload agrees with legacy renderer" (chunk "data" old == chunk "data" new)
  assert "PCM24 uses 24 valid bits and stereo speaker mask" $
    BS.take 2 (chunk "fmt " new) == BS.pack [254,255] && BS.take 6 (BS.drop 18 (chunk "fmt " new)) == BS.pack [24,0,3,0,0,0]

  forM_ [ "{\"mode\":\"range\"}"
        , "{\"format\":\"pcm24\",\"layers\":[{\"id\":\"a\",\"tracks\":[\"left\"]}]}"
        , "{\"format\":\"float32\",\"layers\":[{\"id\":\"a\",\"tracks\":[\"missing\"]}]}"
        , "{\"format\":\"float32\",\"layers\":[{\"id\":\"a\",\"tracks\":[\"left\"]},{\"id\":\"b\",\"tracks\":[\"left\"]}]}"
        , "{\"format\":\"float32\",\"targets\":[{\"kind\":\"tracks\"}],\"layers\":[{\"id\":\"a\",\"tracks\":[\"left\"]}]}"
        , "{\"mode\":\"range\",\"range\":{\"unit\":\"frames\",\"start\":0.5,\"end\":2}}"
        , "{\"mode\":\"loop\",\"loopTail\":{\"frames\":3,\"fadeFrames\":4}}"
        , "{\"targets\":[{\"kind\":\"bus\",\"id\":\"missing\"}]}"
        ] $ \spec -> do
    invalid <- request spec
    let destination = scratch </> "invalid"
    failure <- exportBundle destination compilation plan invalid
    absent <- not <$> doesPathExist destination
    assert "invalid request creates no destination" (isLeft failure && absent)
  createDirectory (scratch </> "existing")
  BS.writeFile (scratch </> "existing" </> "read-me.txt") "before"
  duplicate <- exportBundle (scratch </> "existing") compilation plan defaultExport
  original <- BS.readFile (scratch </> "existing" </> "read-me.txt")
  assert "existing directories stay intact" (isLeft duplicate && original == "before")
  let concurrently = exportBundle (scratch </> "same-target") compilation plan preview
  one <- newEmptyMVar
  two <- newEmptyMVar
  _ <- forkFinally concurrently (putMVar one)
  _ <- forkFinally concurrently (putMVar two)
  results <- sequence [takeMVar one >>= must, takeMVar two >>= must]
  assert "exactly one concurrent publisher succeeds" (length (filter isRight results) == 1)
  leftovers <- listDirectory scratch
  assert "temporary work removed on success and conflicts" (all (not . isPrefixOf ".aya-export-") leftovers)
  putStrLn "export-tests: history, sync, markers, folds, formats, silence, and atomic publication passed"
  where
    number :: Int -> BS.ByteString
    number = LBS.toStrict . encode

music :: Project
music = emptyProject
  { projectTempo = 120, projectLengthBeats = 3, projectLoop = Loop True 0.5 1.125
  , projectTracks = [left, right], projectPatterns = [lead, answer]
  , projectClips = [Clip (Id "lead-clip") (Id "left") (Id "lead") 0 3 0 1,
                    Clip (Id "answer-clip") (Id "right") (Id "answer") 0 3 0 1]
  , projectMixer = Mix.Mixer [(Mix.defaultStrip "left") {Mix.stripOutput = "group"}] [Mix.defaultStrip "group"] []
  , projectConductor = Clock.Conductor [Clock.TempoChange 1 90] []
    [Clock.Marker "origin" (Clock.MarkerBeat 0), Clock.Marker "loop-end" (Clock.MarkerBeat (9 % 8))]
  }
  where
    left = (defaultTrack (Id "left") "Left pluck" Pluck) {trackPan = -1, trackPatch = testPatch}
    right = (defaultTrack (Id "right") "Right bell" Bell) {trackPan = 1, trackPatch = testPatch}
    testPatch = defaultPatch {patchRelease = 0.22, patchDelaySend = 0.2,
      patchDelayBeats = 0.25, patchDelayFeedback = 0.18}
    lead = Pattern (Id "lead") "Lead" 3 [Note (Id "lead-1") 0.125 1.25 60 0.95] Nothing []
    answer = Pattern (Id "answer") "Answer" 3
      [Note (Id "answer-1") 0.95 0.08 69 0.85, Note (Id "answer-2") 1.125 0.5 76 0.95] Nothing []

request :: LBS.ByteString -> IO ExportRequest
request = must . eitherDecode

must :: Show e => Either e a -> IO a
must = either (fail . show) pure

mustIO :: Show e => IO (Either e a) -> IO a
mustIO action = action >>= must

assert :: String -> Bool -> IO ()
assert label ok = unless ok (fail label)

field :: FromJSON a => Key -> Value -> IO a
field key = must . parseEither (withObject "manifest" (.: key))

assertField :: (Eq a, Show a, FromJSON a) => Key -> a -> Value -> IO ()
assertField key expected value = field key value >>= \actual ->
  assert (show key ++ " expected " ++ show expected ++ ", got " ++ show actual) (actual == expected)

findEntry :: Key -> Text -> [Value] -> IO Value
findEntry key text = walk
  where
    walk [] = fail ("Missing manifest entry: " ++ show text)
    walk (item : rest) = do
      candidate <- must (parseEither (withObject "manifest entry" (.:? key)) item)
      if candidate == Just text then pure item else walk rest

data Wave = Wave { totalBytes :: Int, chunks :: Map.Map BS.ByteString BS.ByteString }

readWave :: FilePath -> IO Wave
readWave path = do
  bytes <- LBS.readFile path
  case G.runGetOrFail (parseWave (toInteger (LBS.length bytes))) bytes of
    Left (_, _, problemText) -> fail (path ++ ": " ++ problemText)
    Right (remaining, _, wave) -> do
      assert ("consumed whole RIFF " ++ path) (LBS.null remaining)
      pure wave

parseWave :: Integer -> G.Get Wave
parseWave bytes = do
  riff <- G.getByteString 4
  size <- G.getWord32le
  isWave <- G.getByteString 4
  unless (riff == "RIFF" && isWave == "WAVE" && toInteger size + 8 == bytes) (fail "invalid RIFF header")
  Wave (fromInteger bytes) . Map.fromList <$> readChunks
  where
    readChunks = do
      done <- G.isEmpty
      if done then pure [] else do
        tag <- G.getByteString 4
        n <- fromIntegral <$> G.getWord32le
        content <- G.getByteString n
        G.skip (n `rem` 2)
        ((tag, content) :) <$> readChunks

chunk :: BS.ByteString -> Wave -> BS.ByteString
chunk tag wave = Map.findWithDefault BS.empty tag (chunks wave)

samples32 :: Wave -> V.Vector Float
samples32 wave = V.map castWord32ToFloat (words32 (chunk "data" wave))

getWords :: BS.ByteString -> [Int]
getWords = map fromIntegral . V.toList . words32

words32 :: BS.ByteString -> V.Vector Word32
words32 packed = G.runGet (V.replicateM (BS.length packed `quot` 4) G.getWord32le) (LBS.fromStrict packed)

cueOffsets :: BS.ByteString -> [Int]
cueOffsets packed = G.runGet parse (LBS.fromStrict packed)
  where
    parse = do
      n <- fromIntegral <$> G.getWord32le
      sequence [G.skip 20 >> fromIntegral <$> G.getWord32le | _ <- ([1 .. n] :: [Int])]

channelPeak :: Int -> V.Vector Float -> Float
channelPeak channel signal = V.maximum $
  V.generate (V.length signal `quot` 2) (\frame -> abs (signal V.! (frame * 2 + channel)))
