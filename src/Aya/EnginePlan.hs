{-# LANGUAGE OverloadedStrings #-}
module Aya.EnginePlan (toAudioPlan, beatFrame, frameBeat, decodeAsset, assetFromWave) where

import Aya.Compile
import qualified Aya.Conductor as Clock
import Aya.Project
import qualified Aya.Audio as Audio
import Control.Monad (when)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Base64 as Base64
import Data.Int (Int64)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Scientific (fromFloatDigits)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text

beatFrame :: Double -> Beat -> Int64
beatFrame tempo position =
  fromInteger (Clock.secondsToFrame (toRational position * 60 / toRational (fromFloatDigits tempo)))

frameBeat :: Double -> Int64 -> Double
frameBeat tempo frame = fromIntegral frame * tempo / (60 * fromIntegral Audio.sampleRate)

decodeAsset :: Asset -> Either [DomainError] Audio.AudioSample
decodeAsset asset = do
  bytes <- case Base64.decode (Text.encodeUtf8 (assetData asset)) of
    Left message -> Left (problem path "base64" ("WAVの埋込み形式が壊れています: " <> Text.pack message))
    Right value -> Right value
  pcm <- wavePCM path bytes
  let matches actual declared = declared == 0 || declared == actual
  if and [matches (Audio.pcmSampleRate pcm) (assetSampleRate asset),matches (Audio.pcmChannels pcm) (assetChannels asset),matches (Audio.pcmFrames pcm) (assetFrames asset)]
    then Right (Audio.AudioSample (unId (assetId asset)) pcm)
    else Left (problem path "asset-metadata" "WAVの内容と保存された素材情報が一致しません。元のWAVを読み込み直してください。")
  where path = "assets." <> unId (assetId asset)

wavePCM :: Text -> BS.ByteString -> Either [DomainError] Audio.PCM
wavePCM path bytes = case Audio.decodeWave bytes of
  Left (Audio.AudioError message) -> Left (problem path "wave" message)
  Right pcm -> Right pcm

assetFromWave :: Id -> Text -> BS.ByteString -> Either [DomainError] Asset
assetFromWave ident name bytes = do
  pcm <- wavePCM "assets" bytes
  pure (Asset ident name (Text.decodeUtf8 (Base64.encode bytes)) (Audio.pcmSampleRate pcm) (Audio.pcmChannels pcm) (Audio.pcmFrames pcm))

toAudioPlan :: Compilation -> Either [DomainError] Audio.AudioPlan
toAudioPlan compilation = do
  let settings = projectLoop project
      start = frame (loopStart settings)
      end = frame (loopEnd settings)
      loopFrames = if loopEnabled settings then Just (start,end) else Nothing
  when (loopEnabled settings && start == end) $
    Left (problem "loop" "subsample-loop" "ループの両端が同じサンプル位置に丸められます。範囲を広げてください。")
  samples <- traverse decodeAsset (projectAssets project)
  tracks <- traverse audioTrack (projectTracks project)
  notes <- traverse audioNote (resolvedNotes resolved)
  let plan = (Audio.AudioPlan (fromRational initialBpm) (frame (projectLengthBeats project))
        (projectMasterGain project) loopFrames tracks notes samples
        ) { Audio.planMixer = projectMixer project
          , Audio.planSilenceFrame = projectSilenceFrame project
          , Audio.planTempoEvents = [(fromInteger at, fromRational bpm) | (at, bpm) <- tempoChanges]
          }
  case Audio.validateAudioPlan plan of
    Left (Audio.AudioError message) -> Left (problem "audioPlan" "audio-capacity" message)
    Right () -> Right plan
  where
    project = compiledProject compilation; resolved = compiledResolved compilation
    timeline = compiledTimeline compilation
    (_, initialBpm) :| tempoChanges = Clock.timelineFrameTempos timeline
    -- Compiled in-song positions fit Int64 by the four-hour bound.
    frame = fromInteger . Clock.beatToFrame timeline . toRational
    anySolo = any trackSolo (projectTracks project)
    audioTrack track = do
      lanes <- traverse (audioAutomation track) supported
      pure (Audio.AudioTrack (unId (trackId track)) instrument (trackGain track) (trackPan track)
        (trackMute track || (anySolo && not (trackSolo track))) (audioPatch (trackPatch track))
        (unId <$> trackAssetId track) lanes)
      where
        instrument = audioInstrument (trackInstrument track)
        supported = filter (Audio.supportsParameter instrument . audioParameter . automationParameter)
          (trackAutomation track)
    audioAutomation track automation = do
      let points = [(frame (pointBeat p),pointValue p) | p <- automationPoints automation]
          frames = map fst points
          parameter = automationParameter automation
          path = "tracks." <> unId (trackId track) <> ".automation." <> Text.pack (show parameter)
      when (or (zipWith (==) frames (drop 1 frames))) $
        Left (problem path "subsample-automation" "オートメーションの点が同じサンプル位置に丸められます。時刻を離してください。")
      pure (Audio.Automation (audioParameter parameter) points)
    audioNote note =
      let start = frame (resolvedStart note)
          duration = frame (resolvedStart note + resolvedDuration note) - start
      in if duration <= 0
           then Left (problem "notes.duration" "subsample-note" "音符の両端が同じサンプル位置に丸められます。長さを伸ばすか発音位置を動かしてください。")
           else Right (Audio.AudioNote (unId (resolvedNoteId note)) (unId (resolvedTrackId note)) start duration
             (resolvedFrequency note) (resolvedVelocity note))

audioPatch :: Patch -> Audio.AudioPatch
audioPatch patch = Audio.AudioPatch
  { Audio.patchAttack = patchAttack patch, Audio.patchRelease = patchRelease patch
  , Audio.patchCutoff = patchCutoff patch, Audio.patchResonance = patchResonance patch
  , Audio.patchTone = patchTone patch, Audio.patchDelaySend = patchDelaySend patch
  , Audio.patchDelayBeats = patchDelayBeats patch, Audio.patchDelayFeedback = patchDelayFeedback patch
  , Audio.patchWobbleRate = patchWobbleRate patch
  , Audio.patchSynth = patchSynth patch
  }
