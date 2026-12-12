{-# LANGUAGE OverloadedStrings #-}
module Aya.Export.Region
  ( FrameSpan(..), spanLength, Fold(..), resolveSpans, resolveRange, resolvePosition
  , resolveFold, notesBefore, require
  ) where

import qualified Aya.Audio as Audio
import Aya.Audio (Frame)
import qualified Aya.Conductor as Clock
import Aya.Export.Request
import Aya.Project (DomainError, problem)
import Control.Monad (unless)
import Data.Maybe (fromMaybe, isJust)
import Data.Ratio (denominator)
import Data.Text (Text)

data FrameSpan = FrameSpan { firstFrame :: !Frame, endFrame :: !Frame }

spanLength :: FrameSpan -> Frame
spanLength span' = endFrame span' - firstFrame span'

data Fold = Fold { tailFrames :: !Frame, fadeFrames :: !Frame }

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
    foldSpec <- resolveFold plan selection (requestTail request)
    pure (selection, selection, Just foldSpec)
  where
    nominal = Audio.planLengthFrames plan
    available = Audio.renderLength plan
    forbid field value = require (not (isJust value)) field "not-applicable" "Field is not accepted in this export mode"

-- The requested end is a gate on new onsets. Notes already in flight can
-- outlive the period, and the mixer may continue ringing after their release.
resolveFold :: Audio.AudioPlan -> FrameSpan -> Maybe TailSpec -> Either [DomainError] Fold
resolveFold plan selection spec = do
  let end = endFrame selection
      lastGate = maximum (end : map noteEnd (notesBefore end plan))
      automaticTail = min (available - end) (lastGate - end + max 0 (available - nominal))
      TailSpec lengthUsed fadeUsed = fromMaybe (TailSpec Nothing Nothing) spec
      frames = fromMaybe automaticTail lengthUsed
      fade = fromMaybe (min (fromIntegral Audio.sampleRate `quot` 20) frames) fadeUsed
  require (frames >= 0 && frames <= available - end) "loopTail.frames" "bounds"
    "Tail frames must fit between the loop end and the project render end"
  require (fade >= 0 && fade <= frames) "loopTail.fadeFrames" "bounds"
    "Tail fade must fit within the folded tail"
  pure (Fold frames fade)
  where
    available = Audio.renderLength plan
    nominal = Audio.planLengthFrames plan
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

notesBefore :: Frame -> Audio.AudioPlan -> [Audio.AudioNote]
notesBefore frame = filter ((< frame) . Audio.noteStartFrame) . Audio.planNotes

require :: Bool -> Text -> Text -> Text -> Either [DomainError] ()
require ok path code message = unless ok (Left (problem path code message))
