{-# LANGUAGE OverloadedStrings #-}
-- | One musical period in several interchangeable orchestrations. Each is
-- a complete mix: nonlinear sends, inserts and bus dynamics are evaluated
-- afresh. At playback interpolate between files at the same frame offset.
module Aya.Loop
  ( LoopRequest, loopSchema, loopBundle
  , LoopPlan, planLoop, loopReport, loopWaveBytes, writeLoop
  ) where

import qualified Aya.Audio as Audio
import Aya.Audio.Wave (quantizePCM24)
import Aya.Compile (Compilation, compiledProject, compiledTimeline)
import qualified Aya.Conductor as Clock
import Aya.Export.Bundle (writeBundle)
import Aya.Export.Region
import Aya.Export.Request (RangeSpec, TailSpec(..), WaveFormat(PCM16), fields, rangeSchema, tailSchema)
import Aya.Export.Wave (WaveLayout, layoutWave, waveBytes, writeWaveHeader, writeSpool, foldTailBlock)
import Aya.Loop.Level
import Aya.Loop.Preview
import Aya.Project (DomainError, projectId, projectLengthBeats, problem)
import Control.Monad (forM_, unless, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Data.Aeson (FromJSON(..), Value, object, (.=), (.:), (.:!), (.!=))
import Data.Aeson.Types (Pair)
import Data.Bifunctor (first)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List.NonEmpty (NonEmpty(..))
import qualified Data.List.NonEmpty as NE
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector.Storable as V
import System.FilePath ((</>))
import System.IO (IOMode(ReadMode, ReadWriteMode, WriteMode), SeekMode(AbsoluteSeek), hSeek, withBinaryFile)

data State = State !Text ![Text]
data LoopRequest = LoopRequest !Double !(Maybe RangeSpec) !(Maybe TailSpec) ![State] !(Maybe Path)

instance FromJSON State where
  parseJSON = fields "loop state" ["id","mute"] $ \o -> State <$> o .: "id" <*> o .: "mute"

instance FromJSON LoopRequest where
  parseJSON = fields "loop" ["rmsDbfs","range","loopTail","states","path"] $ \o ->
    LoopRequest <$> o .: "rmsDbfs" <*> o .:! "range" <*> o .:! "loopTail" <*> o .:! "states" .!= [] <*> o .:! "path"

maxStates :: Int
maxStates = 8

loopSchema :: Value
loopSchema = object
  [ "$schema" .= ("https://json-schema.org/draft/2020-12/schema" :: Text)
  , "title" .= ("One period of aligned, interchangeable stereo PCM16 mixes" :: Text)
  , "type" .= ("object" :: Text), "additionalProperties" .= False
  , "required" .= (["rmsDbfs"] :: [Text])
  , "properties" .= object
      [ "rmsDbfs" .= object ["type" .= ("number" :: Text), "minimum" .= (-90 :: Int), "maximum" .= (0 :: Int)]
      , "range" .= rangeSchema, "loopTail" .= tailSchema, "path" .= pathSchema
      , "states" .= object
          [ "type" .= ("array" :: Text), "maxItems" .= maxStates
          , "items" .= object
              [ "type" .= ("object" :: Text), "additionalProperties" .= False
              , "required" .= (["id","mute"] :: [Text])
              , "properties" .= object
                  [ "id" .= object ["type" .= ("string" :: Text), "pattern" .= ("^[a-z][a-z0-9_-]{0,47}$" :: Text)
                                   , "not" .= object ["const" .= ("master" :: Text)]]
                  , "mute" .= object ["type" .= ("array" :: Text), "uniqueItems" .= True
                                     , "items" .= object ["type" .= ("string" :: Text)]]
                  ]
              ]
          ]
      ]
  , "examples" .= [object ["rmsDbfs" .= (-19 :: Int)]]
  ]

-- Frame span, fold and layout are admitted together. No caller can supply
-- a PCM header with a different period, or a signed tail length.
data Period = Period !FrameSpan !Fold !WaveLayout

-- The admitted snapshot is also the render input. Planning uses the real
-- header and resolved clock, without touching the filesystem or running DSP.
data LoopPlan = LoopPlan !Compilation !Audio.AudioPlan !Period !Double !(NonEmpty State) !(Maybe Route)

planLoop :: Compilation -> Audio.AudioPlan -> LoopRequest -> Either [DomainError] LoopPlan
planLoop score plan (LoopRequest db range requested states path) = do
  first (problem "audioPlan" "audio" . Audio.audioErrorMessage) (Audio.validateAudioPlan plan)
  let nominal = Audio.planLengthFrames plan
      timeline = compiledTimeline score
      available = Set.fromList (map Audio.trackId (Audio.planTracks plan))
      unique xs = Set.size (Set.fromList xs) == length xs
      lower c = c >= 'a' && c <= 'z'
      allowed c = lower c || (c >= '0' && c <= '9') || c == '_' || c == '-'
      valid name = case Text.uncons name of
        Just (c,cs) -> lower c && Text.all allowed cs && Text.length name <= 48 && name /= "master"
        Nothing -> False
  require (Clock.beatToFrame timeline (toRational (projectLengthBeats (compiledProject score))) == toInteger nominal)
    "audioPlan" "snapshot-mismatch" "Compilation and audio plan must have the same length"
  require (db >= -90 && db <= 0) "rmsDbfs" "bounds" "Choose a target in [-90,0] dBFS"
  require (length states <= maxStates) "states" "capacity" "Choose up to eight alternate mixes"
  require (unique [name | State name _ <- states]) "states" "duplicate-state" "Use unique state IDs"
  forM_ states $ \(State name muted) -> do
    require (valid name) "states.id" "state-id" "Use a short lowercase slug other than master"
    require (unique muted) "states.mute" "duplicate-track" "Mention a track only once in each state"
    forM_ muted $ \key -> require (Set.member key available) "states.mute" "unknown-track" ("Unknown track: " <> key)
  span' <- maybe (Right (FrameSpan 0 nominal)) (resolveRange timeline nominal) range
  let TailSpec size fade = maybe (TailSpec Nothing Nothing) id requested
      -- Keep the full finite tail by default, even its very last sample.
      period = spanLength span'
  foldSpec <- resolveFold plan span' (Just (TailSpec size (Just (maybe 0 id fade))))
  layout <- first (problem "range" "riff-size") (layoutWave PCM16 period [] False)
  route <- traverse (resolvePath timeline span' ("master" : [name | State name _ <- states])) path
  pure (LoopPlan score plan (Period span' foldSpec layout) db (State "master" [] :| states) route)

filename :: Text -> FilePath
filename "master" = "master.wav"
filename key = "state-" ++ Text.unpack key ++ ".wav"

-- Round on the very same PCM24 grid as `aya-score render` *before*
-- summation. Accumulate with headroom. Even a very short period can accept
-- a release spanning several turns of the loop.
bounce :: Period -> Audio.AudioPlan -> FilePath -> State -> IO (Either [DomainError] Meter)
bounce (Period selected foldSpec _) source scratch (State name mute) =
  withBinaryFile (scratch </> filename name) ReadWriteMode $ \spool -> do
    cursor <- newIORef start
    clipped <- newIORef False
    result <- Audio.streamAudio plan start (end + tailSize) [Audio.RawMaster] $ \offset taps -> case taps of
      [(Audio.RawMaster, raw)] -> do
        next <- readIORef cursor
        let count = fromIntegral (V.length raw `quot` 2)
            body = fromIntegral (max 0 (min count (end-offset)))
        unless (next == offset && count > 0 && even (V.length raw))
          (ioError (userError "Non-contiguous loop audio"))
        when (V.any (\x -> not (abs x <= 1)) raw) (writeIORef clipped True)
        let pcm = V.map (\v -> fromIntegral (quantizePCM24 v) / 8388608) raw
            (inside,after) = V.splitAt (2*body) pcm
        unless (V.null inside) (writeSpool spool inside)
        unless (V.null after) (foldTailBlock spool period (max 0 (offset-end)) fade after)
        writeIORef cursor (offset + count)
      _ -> ioError (userError "Expected exactly one master tap")
    lastFrame <- readIORef cursor
    tooHot <- readIORef clipped
    case result of
      Left err -> pure (Left (problem name "render" (Audio.audioErrorMessage err)))
      Right ()
        | lastFrame /= end + tailSize -> pure (Left (problem name "incomplete" "Engine stopped before the release ended"))
        | tooHot -> pure (Left (problem name "clipping" "Lower the project master before loop normalization"))
        | otherwise -> hSeek spool AbsoluteSeek 0 >> Right <$> measure period spool
  where
    FrameSpan start end = selected
    period = spanLength selected
    Fold tailSize fadeSize = foldSpec
    fade i | fadeSize == 0 = 1
           | otherwise = min 1 (fromIntegral (tailSize-1-i) / fromIntegral fadeSize)
    hidden = Set.fromList mute
    mask t = t { Audio.trackMuted = Audio.trackMuted t || Set.member (Audio.trackId t) hidden }
    plan = source { Audio.planTracks = map mask (Audio.planTracks source)
                  , Audio.planNotes = notesBefore end source }

loopBundle :: FilePath -> Compilation -> Audio.AudioPlan -> LoopRequest -> IO (Either [DomainError] Value)
loopBundle output score plan request = case planLoop score plan request of
  Left errors -> pure (Left errors)
  Right prepared -> writeLoop output prepared

loopWaveBytes :: LoopPlan -> Integer
loopWaveBytes (LoopPlan _ _ (Period _ _ layout) _ states route) =
  waveBytes layout * (toInteger (NE.length states) + maybe 0 (const 1) route)

loopReport :: LoopPlan -> Value
loopReport prepared@(LoopPlan _ _ (Period selected _ _) _ states _) = object $
  description prepared ++
  [ "scratchBytes" .= (16 * toInteger (spanLength selected) * toInteger (NE.length states))
  , "files" .= [object (fileInfo (spanLength selected) state) | state <- NE.toList states]
  ]

description :: LoopPlan -> [Pair]
description prepared@(LoopPlan score _ (Period selected foldSpec _) db _ route) =
  [ "schemaVersion" .= (1 :: Int), "projectId" .= projectId (compiledProject score)
  , "sampleRate" .= Audio.sampleRate, "channels" .= (2 :: Int), "bitsPerSample" .= (16 :: Int)
  , "lengthFrames" .= spanLength selected, "startFrame" .= firstFrame selected, "endFrameExclusive" .= endFrame selected
  , "tailFrames" .= tailFrames foldSpec, "fadeFrames" .= fadeFrames foldSpec
  , "rmsDbfs" .= db, "wavBytes" .= loopWaveBytes prepared
  , "mix" .= ("Interpolate at a common frame index with nonnegative weights summing to one." :: Text)
  , "markers" .= cueOffsets (compiledTimeline score) selected
  , "beats" .= beatOffsets (compiledTimeline score) selected, "preview" .= fmap previewInfo route
  ]

fileInfo :: Audio.Frame -> State -> [Pair]
fileInfo frames (State key muted) =
  ["id" .= key, "name" .= filename key, "mute" .= muted, "frames" .= frames]

writeLoop :: FilePath -> LoopPlan -> IO (Either [DomainError] Value)
writeLoop output prepared@(LoopPlan _ plan period@(Period selected _ layout) db allStates route) =
  writeBundle output $ \folder scratch -> runExceptT $ do
    let frames = spanLength selected
        deliver envelope (state@(State key _), meter) = do
          let file = filename key
          result <- withBinaryFile (scratch </> file) ReadMode $ \src ->
            withBinaryFile (folder </> file) WriteMode $ \dest -> do
              writeWaveHeader layout dest
              encodePeriod frames envelope meter src dest
          pure $ object $ fileInfo frames state ++
            [ "foldedRms" .= measuredRms meter, "samplePeak" .= outputPeak result
            , "rms" .= outputRms result
            , "seamStep" .= object ["left" .= seamLeft result, "right" .= seamRight result]
            ]
    meters <- traverse (ExceptT . bounce period plan scratch) allStates
    envelope <- either (throwE . problem "master" "level") pure (link db meters)
    files <- liftIO (traverse (deliver envelope) (NE.zip allStates meters))
    liftIO (mapM_ (renderPreview layout folder filename) route)
    pure $ object ("files" .= files : description prepared)

cueOffsets :: Clock.Timeline -> FrameSpan -> [Value]
cueOffsets timeline (FrameSpan start end) =
  [ object ["name" .= Clock.resolvedMarkerName m, "offsetFrame" .= (f - toInteger start)]
  | m <- Clock.timelineMarkers timeline, let f = Clock.resolvedMarkerFrame m
  , f >= toInteger start, f < toInteger end ]

-- Quantize each absolute beat once, then subtract the quantized origin.
-- Repeatedly adding a rounded duration would drift even at constant tempo.
beatOffsets :: Clock.Timeline -> FrameSpan -> [Value]
beatOffsets timeline (FrameSpan start end) =
  [ object ["beat" .= beat, "offsetFrame" .= (f - toInteger start)]
  | beat <- [floor (Clock.frameToBeat timeline start) .. ceiling (Clock.frameToBeat timeline end)]
  , let f = Clock.beatToFrame timeline (fromInteger beat)
  , f >= toInteger start, f < toInteger end ]
