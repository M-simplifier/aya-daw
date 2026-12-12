{-# LANGUAGE OverloadedStrings #-}
module Aya.Edit.Automation
  ( lanesInScope, describeLanes, writeCurve, curveChanges
  ) where

import qualified Aya.Audio.Types as Audio
import Aya.Compile (Compilation)
import Aya.Edit.Protocol
import Aya.Project
import Control.Monad (unless)
import Data.Aeson (Value(..), object, (.=))
import Data.List (find)

lanesInScope :: Scope -> [AutomationParameter]
lanesInScope scope =
  [p | p <- [minBound..maxBound], includesLane scope p, supported (scopeTrack scope) p]

supported :: Track -> AutomationParameter -> Bool
supported t = Audio.supportsParameter (audioInstrument (trackInstrument t)) . audioParameter

fallback :: Track -> AutomationParameter -> Double
fallback track parameter = case parameter of
  Gain -> trackGain track
  Pan -> trackPan track
  Cutoff -> patchCutoff patch
  WobbleRate -> patchWobbleRate patch
  PmIndex -> Audio.synthPmIndex synth
  Fold -> Audio.synthFold synth
  Drive -> Audio.synthDrive synth
  Vowel -> Audio.synthVowel synth
  Expression -> 0.6
  where
    patch = trackPatch track
    synth = patchSynth patch

lanePoints :: Track -> AutomationParameter -> [Point]
lanePoints t p = maybe [] automationPoints (find ((==p) . automationParameter) (trackAutomation t))

-- The engine interpolates between rendered frames, including across tempo
-- changes. A beat-linear cut through a ramp would change the surrounding mix.
level :: Compilation -> Track -> AutomationParameter -> Beat -> Double
level compiled track parameter pos = case lanePoints track parameter of
  [] -> fallback track parameter
  p:ps -> walk p ps
  where
    at = frameAt compiled . pointBeat
    frame = frameAt compiled pos
    walk left [] = pointValue left
    walk left (right:rest)
      | frame <= at left = pointValue left
      | frame >= at right = walk right rest
      | otherwise = pointValue left + (pointValue right - pointValue left)
          * fromInteger (frame - at left) / fromInteger (at right - at left)

describeLanes :: Compilation -> Scope -> [Value]
describeLanes compiled scope = map (describe compiled scope (scopeTrack scope)) (lanesInScope scope)

describe :: Compilation -> Scope -> Track -> AutomationParameter -> Value
describe compiled scope track p = object
  [ "parameter" .= p, "startValue" .= level compiled track p first, "endValue" .= level compiled track p end
  , "points" .= [v | v <- lanePoints track p, pointBeat v >= first, pointBeat v <= end]
  , "range" .= limits ]
  where
    first = scopeStart scope
    end = scopeEnd scope
    limits = if p == Gain then (0,2) else Audio.parameterRange (audioParameter p)

writeCurve :: Compilation -> Scope -> Track -> AutomationParameter -> [Point] -> Result Track
writeCurve compiled scope track parameter requested = do
  ensure (includesLane scope parameter) "parameter" "scope-violation"
    "The requested automation lane is outside this selection. Use a track or matching parameter scope."
  ensure (supported track parameter) "parameter" "unsupported-parameter"
    "This instrument does not use that parameter. Choose a lane from query.automation."
  ensure (strict (map pointBeat requested)) "points" "automation-order"
    "Use increasing beats without duplicates."
  ensure (all (\p -> pointBeat p >= first && pointBeat p < end) requested) "points" "scope-violation"
    "Automation points must be in [start,end). The original level at end is preserved automatically."
  ensure (all legalValue requested) "points" "automation-range"
    ("Use automation values in " <> display limits <> ".")
  (left,interior) <- case requested of
    p:rest | pointBeat p == first -> do
      ensure (first == 0 || pointValue p == boundary first) "points" "automation-anchor"
        "Changing the starting level would alter an earlier ramp. Put the first changed point after start."
      pure (p,rest)
    _ -> pure (Point first (boundary first),requested)
  let old = lanePoints track parameter
      merged = takeWhile ((<first) . pointBeat) old ++ [left] ++ interior
        ++ [Point end (boundary end)] ++ dropWhile ((<=end) . pointBeat) old
      frames = map (frameAt compiled . pointBeat) merged
      newLane = Automation parameter merged
      replace lane = if automationParameter lane == parameter then newLane else lane
      lanes = trackAutomation track
      same = pointValue left == boundary first
        && interior == [p | p <- old, pointBeat p > first && pointBeat p < end]
  -- In particular, clearing an already empty interval must not create a
  -- constant lane that would later override the musician's track fader.
  unless same $ do
    ensure (length merged <= 4096) "points" "capacity" "A lane may hold 4096 points including boundary levels."
    ensure (strict frames) "points" "automation-frames"
      "Two automation points coincide after frame conversion. Leave at least one frame between points."
    ensure (all survivesSave merged) "points" "automation-precision"
      "This boundary cannot round-trip as a project point. Use a nearby decimal beat."
  pure track {trackAutomation = if same then lanes else if any ((==parameter) . automationParameter) lanes
                               then map replace lanes else lanes ++ [newLane]}
  where
    first = scopeStart scope
    end = scopeEnd scope
    boundary = level compiled track parameter
    strict xs = and (zipWith (<) xs (drop 1 xs))
    limits = if parameter == Gain then (0,2) else Audio.parameterRange (audioParameter parameter)
    legalValue p = pointValue p >= fst limits && pointValue p <= snd limits
    survivesSave p = let t = pointBeat p in fromDecimal (beats t) == t

curveChanges :: Compilation -> Scope -> Track -> [Value]
curveChanges compiled scope track =
  [ object ["kind" .= String "automation","before" .= describe compiled scope old p
                                         ,"after" .= describe compiled scope track p]
  | p <- lanesInScope scope, lanePoints old p /= lanePoints track p ]
  where old = scopeTrack scope
