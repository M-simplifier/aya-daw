{-# LANGUAGE OverloadedStrings #-}
module Aya.Export (ExportRequest, defaultExport, exportSchema, estimateExport, exportBundle) where

import qualified Aya.Audio as Audio
import Aya.Audio (Frame)
import qualified Aya.Audio.Mix as Mix
import Aya.Compile (Compilation, compiledProject, compiledTimeline)
import qualified Aya.Conductor as Clock
import Aya.Export.Request
import Aya.Export.Wave
import Aya.Project (DomainError, projectId, projectLengthBeats, projectTracks, problem, trackId, trackName, unId)
import Control.Monad (forM, forM_, unless, when)
import Data.Aeson (Value, encode, object, toJSON, (.=))
import qualified Data.ByteString.Lazy as LBS
import Data.Char (isControl)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (find, nubBy, sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Set as Set
import Data.Ratio (denominator)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector.Storable as V
import Data.Word (Word32)
import GHC.Float (float2Double)
import System.Directory (createDirectory, createDirectoryIfMissing, doesPathExist,
  makeAbsolute, pathIsSymbolicLink, removeFile, renameDirectory)
import System.FilePath ((</>), dropTrailingPathSeparator, isValid, takeDirectory, takeFileName)
import System.IO (Handle, IOMode(ReadWriteMode, WriteMode), SeekMode(AbsoluteSeek),
  hSeek, withBinaryFile)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.IO.Temp (withTempDirectory)

data FrameSpan = FrameSpan { firstFrame :: !Frame, endFrame :: !Frame }

spanLength :: FrameSpan -> Frame
spanLength span' = endFrame span' - firstFrame span'

data Fold = Fold { tailFrames :: !Frame, fadeFrames :: !Frame }

data Output = Output
  { audioTarget :: !Audio.RenderTarget
  , targetIdentity :: !TargetSpec
  , outputName :: !FilePath
  , outputLabel :: !Text
  }

data Marker = Marker
  { markerIdentity :: !Text
  , markerSource :: !Text
  , markerFrame :: !Frame
  }

data Prepared = Prepared
  { renderSpan :: !FrameSpan
  , selectionSpan :: !FrameSpan
  , tailFold :: !(Maybe Fold)
  , waveLayout :: !WaveLayout
  , outputs :: ![Output]
  , markerReports :: ![Value]
  }

data Sink = Sink
  { sinkOutput :: !Output
  , sinkWave :: !Handle
  , sinkSpool :: !(Maybe Handle)
  , sinkMetrics :: !(IORef WaveMetrics)
  }

-- Frames processed across all passes from the project origin, and total
-- published WAV bytes. Each level needs another pass and the base is a file.
estimateExport :: Compilation -> Audio.AudioPlan -> ExportRequest -> Either [DomainError] (Integer, Integer)
estimateExport compilation plan request = do
  prepared <- prepare compilation plan request
  let groups = length (requestLayers request)
      extraFiles = if groups == 0 then 0 else groups + 1
  pure (toInteger (groups + 1) * toInteger (processUntil prepared),
    toInteger (length (outputs prepared) + extraFiles) * waveBytes (waveLayout prepared))

processUntil :: Prepared -> Frame
processUntil prepared = endFrame (renderSpan prepared) + maybe 0 tailFrames (tailFold prepared)

-- The audio plan and compilation describe one immutable project snapshot.
-- The destination becomes visible only after every file has been closed.
exportBundle :: FilePath -> Compilation -> Audio.AudioPlan -> ExportRequest -> IO (Either [DomainError] Value)
exportBundle destination compilation plan request = case prepare compilation plan request of
  Left errors -> pure (Left errors)
  Right prepared -> do
    result <- tryIOError (writeBundle destination compilation plan request prepared)
    pure $ case result of
      Left failure -> Left (problem "output" "io" (Text.pack (show failure)))
      Right report -> report

prepare :: Compilation -> Audio.AudioPlan -> ExportRequest -> Either [DomainError] Prepared
prepare compilation plan request = do
  audioResult (Audio.validateAudioPlan plan)
  let timeline = compiledTimeline compilation
      project = compiledProject compilation
      endOnTimeline = Clock.beatToFrame timeline (toRational (projectLengthBeats project))
  require (endOnTimeline == toInteger (Audio.planLengthFrames plan))
    "audioPlan" "snapshot-mismatch" "The audio plan and compilation have different project lengths"
  (selected, played, foldSpec) <- resolveSpans timeline plan request
  targets <- resolveTargets compilation plan (requestTargets request)
  validateLayers plan request
  markers <- resolveMarkers timeline (Audio.renderLength plan) (requestMarkers request)
  let inFile marker = markerFrame marker >= firstFrame played && markerFrame marker < endFrame played
      cueIds = Map.fromList [(markerIdentity marker, cueId) | (cueId, marker) <- zip [1..] (filter inFile markers)]
      cues = [(ident, markerFrame marker - firstFrame played) | marker <- markers,
        Just ident <- [Map.lookup (markerIdentity marker) cueIds]]
      reports = map (markerReport timeline played cueIds) markers
  layout <- either (Left . problem "range" "riff-size") Right
    (layoutWave (requestFormat request) (spanLength played) cues (isJust foldSpec))
  pure (Prepared played selected foldSpec layout targets reports)

validateLayers :: Audio.AudioPlan -> ExportRequest -> Either [DomainError] ()
validateLayers plan request = unless (null layers) $ do
  require (length layers <= maxLayers) "layers" "capacity" "Choose up to eight ordered layers"
  require (requestFormat request == Float32 && MasterTarget `elem` requestTargets request)
    "layers" "layer-mode" "Use float32 and include the master in targets"
  require (unique (map layerId layers)) "layers" "duplicate-layer" "Layer IDs must be unique"
  require (unique (concatMap layerTracks layers)) "layers" "duplicate-track" "A track can enter only once"
  forM_ layers $ \layer -> do
    require (validName (layerId layer) && not (null (layerTracks layer)))
      "layers" "layer" "Give each layer an ID and at least one track"
    forM_ (layerTracks layer) $ \ident ->
      require (Set.member ident available) "layers" "unknown-track" ("Unknown layer track: " <> ident)
  where
    layers = requestLayers request
    unique xs = length xs == Set.size (Set.fromList xs)
    available = Set.fromList (map Audio.trackId (Audio.planTracks plan))
    validName x = not (Text.null (Text.strip x)) && Text.length x <= 128 && not (Text.any isControl x)

resolveSpans :: Clock.Timeline -> Audio.AudioPlan -> ExportRequest
  -> Either [DomainError] (FrameSpan, FrameSpan, Maybe Fold)
resolveSpans timeline plan request = case requestMode request of
  ProjectMode -> do
    forbid "range" (requestRange request)
    forbid "context" (requestContext request)
    forbid "loopTail" (requestTail request)
    pure (FrameSpan 0 nominal, FrameSpan 0 available, Nothing)
  RangeMode -> do
    forbid "loopTail" (requestTail request)
    requested <- maybe (Left (problem "range" "required" "Range mode requires a start and end")) Right (requestRange request)
    selection <- resolveRange timeline available requested
    let ContextSpec before after = fromMaybe (ContextSpec 0 0) (requestContext request)
    require (before >= 0 && after >= 0) "context" "nonnegative" "Context lengths must be nonnegative frame counts"
    let played = FrameSpan (firstFrame selection - min before (firstFrame selection))
          (endFrame selection + min after (available - endFrame selection))
    pure (selection, played, Nothing)
  LoopMode -> do
    forbid "context" (requestContext request)
    selection <- case requestRange request of
      Just requested -> resolveRange timeline nominal requested
      Nothing -> case Audio.planLoop plan of
        Just (start, end) -> pure (FrameSpan start end)
        Nothing -> Left (problem "range" "required" "Specify a range or enable a loop in the project")
    let end = endFrame selection
        lastGate = maximum (end : map noteEnd (notesBefore end plan))
        automaticTail = min (available - end) (lastGate - end + max 0 (available - nominal))
        TailSpec lengthUsed fadeUsed = fromMaybe (TailSpec Nothing Nothing) (requestTail request)
        frames = fromMaybe automaticTail lengthUsed
        fade = fromMaybe (min (fromIntegral Audio.sampleRate `quot` 20) frames) fadeUsed
    require (frames >= 0 && frames <= available - end) "loopTail.frames" "bounds"
      "Tail frames must fit between the loop end and the project render end"
    require (fade >= 0 && fade <= frames) "loopTail.fadeFrames" "bounds"
      "Tail fade must fit within the folded tail"
    pure (selection, selection, Just (Fold frames fade))
  where
    nominal = Audio.planLengthFrames plan
    available = Audio.renderLength plan
    forbid field value = require (not (isJust value)) field "not-applicable" "Field is not accepted in this export mode"
    noteEnd note = Audio.noteStartFrame note + Audio.noteDurationFrames note

resolveRange :: Clock.Timeline -> Frame -> RangeSpec -> Either [DomainError] FrameSpan
resolveRange timeline limit (RangeSpec unit start end) = do
  first <- resolvePosition timeline limit "range.start" (Position unit start)
  past <- resolvePosition timeline limit "range.end" (Position unit end)
  require (first < past) "range" "empty" "Start must precede end by at least one frame"
  pure (FrameSpan first past)

resolvePosition :: Clock.Timeline -> Frame -> Text -> Position -> Either [DomainError] Frame
resolvePosition timeline limit path (Position unit time) = do
  require (time >= 0) path "nonnegative" "Time must be nonnegative"
  chosen <- case unit of
    Beats -> pure (Clock.beatToFrame timeline time)
    Seconds -> pure (Clock.secondsToFrame time)
    Frames -> do
      require (denominator time == 1) path "whole-frame" "Frame positions must be integers"
      pure (round time)
  require (chosen >= 0 && chosen <= toInteger limit) path "bounds" "Time is outside the available render range"
  pure (fromInteger chosen)

resolveTargets :: Compilation -> Audio.AudioPlan -> [TargetSpec] -> Either [DomainError] [Output]
resolveTargets compilation plan selected = do
  requested <- concat <$> traverse choose selected
  require (not (null requested)) "targets" "empty" "Select at least one available export target"
  pure (nubBy (\a b -> audioTarget a == audioTarget b) requested)
  where
    labels = Map.fromList [(unId (trackId t), trackName t) | t <- projectTracks (compiledProject compilation)]
    track ident filename = Output (Audio.TrackStem ident) (TrackTarget ident) filename (Map.findWithDefault ident ident labels)
    bus ident filename = Output (Audio.BusStem ident) (BusTarget ident) filename ident
    tracks = [track ident (indexed "track" index) | (index, ident) <- zip [1..] (map Audio.trackId (Audio.planTracks plan))]
    buses = [bus ident (indexed "bus" index) | (index, ident) <- zip [1..] (map Mix.stripId (Mix.mixBuses (Audio.planMixer plan)))]
    choose MasterTarget = pure [Output Audio.RawMaster MasterTarget "master.wav" "Master"]
    choose Tracks = pure tracks
    choose Buses = pure buses
    choose (TrackTarget ident) = named tracks (TrackTarget ident) ident "unknown-track"
    choose (BusTarget ident) = named buses (BusTarget ident) ident "unknown-bus"
    named candidates selectedTarget ident code = case find ((== selectedTarget) . targetIdentity) candidates of
      Just output -> Right [output]
      Nothing -> Left (problem "targets" code ("Unknown export target: " <> ident))
    indexed :: String -> Int -> FilePath
    indexed prefix index = prefix ++ "-" ++ replicate (3 - length digits) '0' ++ digits ++ ".wav"
      where digits = show index

resolveMarkers :: Clock.Timeline -> Frame -> [MarkerSpec] -> Either [DomainError] [Marker]
resolveMarkers timeline limit markers = do
  custom <- traverse resolve markers
  let authored = map projectMarker (Clock.timelineMarkers timeline)
      allMarkers = authored ++ custom
  require (Set.size (Set.fromList (map markerIdentity allMarkers)) == length allMarkers)
    "markers" "duplicate" "Marker names must be unique across project and export request"
  pure (sortOn (\marker -> (markerFrame marker, markerIdentity marker)) allMarkers)
  where
    resolve (MarkerSpec ident time) = do
      require (not (Text.null (Text.strip ident)) && Text.length ident <= 160 && not (Text.any isControl ident))
        "markers.id" "marker-id" "Use a nonblank marker name of at most 160 characters without control characters"
      frame <- resolvePosition timeline limit ("markers." <> ident <> ".time") time
      pure (Marker ident "request" frame)
    projectMarker marker = Marker (Clock.resolvedMarkerName marker) "project" (fromInteger (Clock.resolvedMarkerFrame marker))

markerReport :: Clock.Timeline -> FrameSpan -> Map.Map Text Word32 -> Marker -> Value
markerReport timeline played cueIds marker = object
  [ "id" .= ident, "source" .= markerSource marker, "frame" .= frame
  , "seconds" .= (fromRational (Clock.frameToSeconds frame) :: Double)
  , "beat" .= (fromRational (Clock.frameToBeat timeline frame) :: Double)
  , "offsetFrame" .= (frame - firstFrame played), "inFile" .= isJust cue, "cueId" .= cue
  ]
  where
    ident = markerIdentity marker
    frame = markerFrame marker
    cue = Map.lookup ident cueIds

require :: Bool -> Text -> Text -> Text -> Either [DomainError] ()
require ok path code message = unless ok (Left (problem path code message))

audioResult :: Either Audio.AudioError a -> Either [DomainError] a
audioResult = either (Left . problem "output" "render" . Audio.audioErrorMessage) Right

writeBundle :: FilePath -> Compilation -> Audio.AudioPlan -> ExportRequest -> Prepared -> IO (Either [DomainError] Value)
writeBundle requested compilation plan request prepared
  | null name || name == "." || name == ".." || not (isValid requested) =
      pure (Left (problem "output" "path" "Choose a new named export directory"))
  | otherwise = do
      destination <- dropTrailingPathSeparator <$> makeAbsolute requested
      exists <- occupied destination
      if exists then pure alreadyExists else do
        let parent = takeDirectory destination
        createDirectoryIfMissing True parent
        withTempDirectory parent ".aya-export-" $ \staging -> do
          let bundle = staging </> "bundle"
          createDirectory bundle
          result <- renderArrangement bundle staging plan prepared (requestLayers request)
          case result of
            Left errors -> pure (Left errors)
            Right files -> do
              let report = manifest compilation request prepared files
              LBS.writeFile (bundle </> "manifest.json") (encode report)
              appeared <- occupied destination
              if appeared then pure alreadyExists else do
                renameDirectory bundle destination
                pure (Right report)
  where
    name = takeFileName (dropTrailingPathSeparator requested)
    alreadyExists = Left (problem "output" "exists" "Choose a directory that does not already exist")
    occupied path = do
      exists <- doesPathExist path
      if exists then pure True else do
        link <- tryIOError (pathIsSymbolicLink path)
        case link of
          Right isLink -> pure isLink
          Left failure | isDoesNotExistError failure -> pure False
                       | otherwise -> ioError failure

-- A nonlinear mixer cannot be distributed over solo stems. For the ordered
-- arrangements A0 .. An, deliver F(A0) and F(Ai) - F(Ai-1). The differences
-- telescope even when adding a track changes the compression of other tracks.
-- Only neighbours need to coexist on disk. Render An once with the usual taps.
renderArrangement :: FilePath -> FilePath -> Audio.AudioPlan -> Prepared -> [Layer]
  -> IO (Either [DomainError] [Value])
renderArrangement bundle staging plan prepared layers = do
  full <- render bundle staging plan prepared
  case full of
    Left errors -> pure (Left errors)
    Right files -> do
      extras <- case layers of
        [] -> pure (Right [])
        _ -> do
          first <- prefix bundle "base.wav" layers
          case first of
            Left errors -> pure (Left errors)
            Right metrics -> do
              let base = waveReport prepared "base.wav" (object ["kind" .= ("base" :: Text)]) "Base" metrics
              fmap (fmap (base :)) (steps 1 (bundle </> "base.wav") layers)
      pure ((map (uncurry (fileReport prepared)) files ++) <$> extras)
  where
    prefix folder name hidden = do
      let muted = Set.fromList (concatMap layerTracks hidden)
          mask track = track { Audio.trackMuted = Audio.trackMuted track || Set.member (Audio.trackId track) muted }
          mix = plan { Audio.planTracks = map mask (Audio.planTracks plan) }
          onlyMaster = prepared { outputs = [Output Audio.RawMaster MasterTarget name "Master"] }
      rendered <- render folder staging mix onlyMaster
      pure $ case rendered of
        Left errors -> Left errors
        Right [(_,metrics)] -> Right metrics
        _ -> Left (problem "layers" "master" "Expected exactly one intermediate master")
    steps :: Int -> FilePath -> [Layer] -> IO (Either [DomainError] [Value])
    steps _ _ [] = pure (Right [])
    steps index previous (layer:rest) = do
      let suffix = show index ++ ".wav"
          temp = "state-" ++ suffix
          name = "layer-00" ++ suffix
      next <- if null rest then pure (Right (bundle </> "master.wav"))
              else fmap (fmap (const (staging </> temp))) (prefix staging temp rest)
      case next of
        Left errors -> pure (Left errors)
        Right path -> do
          metrics <- differenceWave (waveLayout prepared) previous path (bundle </> name)
          when (index > 1) (removeFile previous)
          let target = object ["kind" .= ("layer" :: Text), "id" .= layerId layer, "level" .= index]
              report = waveReport prepared name target (layerId layer) metrics
          fmap (fmap (report :)) (steps (index + 1) path rest)

render :: FilePath -> FilePath -> Audio.AudioPlan -> Prepared -> IO (Either [DomainError] [(Output,WaveMetrics)])
render bundle staging initial prepared = withSinks (outputs prepared) $ \sinks -> do
  cursor <- newIORef (firstFrame played)
  streamed <- Audio.streamAudio source (firstFrame played) renderEnd (map (audioTarget . sinkOutput) sinks) $
    \start raw -> do
      next <- readIORef cursor
      let values = map snd raw
          sampleCount = case values of [] -> 0; block : _ -> V.length block
          newEnd = start + fromIntegral (sampleCount `quot` 2)
      unless (start == next && newEnd <= renderEnd && sampleCount > 0 && even sampleCount &&
        map fst raw == map (audioTarget . sinkOutput) sinks && all ((== sampleCount) . V.length) values) $
          ioError (userError "Audio engine supplied a malformed or misaligned block")
      forM_ (zip sinks values) $ \(sink, block) -> emitBlock sink start (V.map float2Double block)
      writeIORef cursor newEnd
  case audioResult streamed of
    Left failure -> pure (Left failure)
    Right () -> do
      delivered <- readIORef cursor
      if delivered /= renderEnd then pure (Left (problem "output" "render" "Audio engine ended before the requested frame")) else do
        reports <- forM sinks $ \sink -> do
          forM_ (sinkSpool sink) (finishPrefix sink)
          metrics <- readIORef (sinkMetrics sink)
          pure (sinkOutput sink,metrics)
        pure (Right reports)
  where
    played = renderSpan prepared
    layout = waveLayout prepared
    period = spanLength played
    folded = maybe 0 tailFrames (tailFold prepared)
    prefix = min folded period
    source = if folded == 0 then initial else initial { Audio.planNotes = notesBefore (endFrame played) initial }
    renderEnd = processUntil prepared
    prefixEnd = firstFrame played + prefix

    withSinks [] use = use []
    withSinks (output : rest) use = withBinaryFile (bundle </> outputName output) WriteMode $ \wave -> do
      writeWaveHeader layout wave
      meter <- newIORef emptyWaveMetrics
      if prefix == 0 then withSinks rest (use . (Sink output wave Nothing meter :)) else do
        seekWaveFrame layout wave prefix
        withBinaryFile (staging </> (outputName output ++ ".spool")) ReadWriteMode $ \spool ->
          withSinks rest (use . (Sink output wave (Just spool) meter :))

    writeBlock sink = writeWaveBlock layout (sinkWave sink) (sinkMetrics sink)
    emitBlock sink start values = do
      let splitAtFrame boundary = 2 * fromIntegral (max 0 (min (fromIntegral (V.length values `quot` 2)) (boundary - start)))
          prefixSamples = splitAtFrame prefixEnd
          bodySamples = splitAtFrame (endFrame played)
          localOffset = max start prefixEnd - firstFrame played
          body = V.slice prefixSamples (bodySamples - prefixSamples) values
      forM_ (sinkSpool sink) $ \spool -> do
        when (prefixSamples > 0) (writeSpool spool (V.take prefixSamples values))
        when (bodySamples < V.length values) $
          foldTailBlock spool period (max 0 (start - endFrame played)) tailGain (V.drop bodySamples values)
      unless (V.null body) (writeBlock sink localOffset body)

    tailGain offset = case tailFold prepared of
      Just foldSpec | fadeFrames foldSpec > 0 ->
        min 1 (fromIntegral (folded - 1 - offset) / fromIntegral (fadeFrames foldSpec))
      _ -> 1

    finishPrefix sink spool = do
      hSeek spool AbsoluteSeek 0
      seekWaveFrame layout (sinkWave sink) 0
      let copy offset = when (offset < prefix) $ do
            let frames = min 4096 (prefix - offset)
            samples <- readSpool spool (fromIntegral frames)
            writeBlock sink offset samples
            copy (offset + frames)
      copy 0

notesBefore :: Frame -> Audio.AudioPlan -> [Audio.AudioNote]
notesBefore frame = filter ((< frame) . Audio.noteStartFrame) . Audio.planNotes

fileReport :: Prepared -> Output -> WaveMetrics -> Value
fileReport prepared output =
  waveReport prepared (outputName output) (toJSON (targetIdentity output)) (outputLabel output)

waveReport :: Prepared -> FilePath -> Value -> Text -> WaveMetrics -> Value
waveReport prepared name target label metrics = object $
  [ "name" .= name, "target" .= target, "label" .= label
  , "frames" .= spanLength (renderSpan prepared), "samplePeak" .= samplePeak metrics
  , "overFullScaleSamples" .= overFullScale metrics, "clippedSamples" .= clippedSamples metrics
  ] ++ ["seamStep" .= seam | Just _ <- [tailFold prepared], Just seam <- [boundaryStep]]
  where
    boundaryStep = do
      (firstL, firstR) <- firstOutputFrame metrics
      (lastL, lastR) <- lastOutputFrame metrics
      pure (object ["left" .= abs (firstL - lastL), "right" .= abs (firstR - lastR)])

manifest :: Compilation -> ExportRequest -> Prepared -> [Value] -> Value
manifest compilation request prepared files = object $
  [ "schemaVersion" .= (1 :: Int), "projectId" .= projectId (compiledProject compilation)
  , "mode" .= requestMode request, "format" .= requestFormat request
  , "sampleRate" .= Audio.sampleRate, "channels" .= (2 :: Int)
  , "range" .= object (rangeFields played ++ ["frames" .= spanLength played])
  , "selection" .= object (rangeFields selection ++
      ["startOffsetFrame" .= (firstFrame selection - firstFrame played)
      ,"endOffsetFrameExclusive" .= (endFrame selection - firstFrame played)])
  , "markers" .= markerReports prepared, "files" .= files
  ] ++ ["layers" .= object ["base" .= ("base.wav" :: Text), "order" .= requestLayers request,
       "playback" .= ("Sum base and layers 1 through level at unity gain, sample aligned. Master is a reference." :: Text)]
       | not (null (requestLayers request))]
    ++ ["loop" .= object
    [ "startOffsetFrame" .= (0 :: Frame), "endOffsetFrameExclusive" .= spanLength played
    , "tailFrames" .= tailFrames foldSpec, "fadeFrames" .= fadeFrames foldSpec
    ] | foldSpec <- maybe [] pure (tailFold prepared)]
  where
    played = renderSpan prepared
    selection = selectionSpan prepared
    rangeFields span' = ["startFrame" .= firstFrame span', "endFrameExclusive" .= endFrame span']
