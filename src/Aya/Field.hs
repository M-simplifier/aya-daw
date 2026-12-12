-- | Offline, deterministic stereo synthesis. Use 'gesture' to write a
-- local sound, vary its controls with 'Path', and check the whole scene
-- once with 'prepareField'. The output of 'renderField' is interleaved
-- Float PCM on Aya's sample clock, without limiting or normalisation.
module Aya.Field
  ( Source(..), Curve(..), valueAt, Gesture(..), gesture, Scene(..)
  , FieldProblem(..), Plan, prepareField, fieldFrames, frameRate
  , renderField, fieldGroups, selectGroup
  ) where

import Aya.Field.Synthesis (renderField)
import Aya.Field.Types
import Data.List (nub)
import Data.Text (Text)

-- | Distinct group names in score order.
fieldGroups :: Plan -> [Text]
fieldGroups (Plan _ _ _ spans) = nub [group g | Span _ _ g <- spans]

-- | Extract a stem with the original duration, headroom and time origin.
selectGroup :: Text -> Plan -> Maybe Plan
selectGroup name (Plan frames key level spans) =
  case [s | s@(Span _ _ g) <- spans, group g == name] of
    [] -> Nothing
    subset -> Just (Plan frames key level subset)
