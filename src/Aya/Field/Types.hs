{-# LANGUAGE OverloadedStrings #-}
module Aya.Field.Types
  ( Source(..), Curve(..), valueAt, Gesture(..), gesture, Scene(..)
  , FieldProblem(..), Plan(..), Span(..), prepareField, fieldFrames, frameRate
  ) where

import Aya.Audio.Types (sampleRate)
import Control.Monad (unless, when)
import Data.Aeson (FromJSON(..), Object, Value(Number), withObject, (.:), (.:?), (.!=))
import Data.Aeson.Key (Key)
import qualified Data.Aeson.KeyMap as KM
import Data.Aeson.Types (Parser)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import Data.Word (Word64)

-- | Editable descriptions. Only a checked 'Plan' can be rendered.
data Source = Breaker | Brook | Rain | Wind | Drop | Wade | Shingle | Breath | Resonance Curve
  deriving (Eq, Show)

-- | Times in a path are local seconds. Hold the nearest value outside its knots.
data Curve = Constant Double | Path [(Double, Double)] deriving (Eq, Show)

valueAt :: Curve -> Double -> Double
valueAt (Constant x) _ = x
valueAt (Path points) t = go points
  where
    go [] = 0
    go ((a,x):rest)
      | t <= a = x
      | otherwise = case rest of
          [] -> x
          (b,y):_ | t < b -> let u = (t-a)/(b-a) in x + (y-x)*u*u*(3-2*u)
          _ -> go rest

data Gesture = Gesture
  { gestureId :: Text
  , group :: Text
  , source :: Source
  , start :: Double
  , duration :: Double
  , gain :: Curve
  , pan :: Curve
  , distance :: Curve
  , activity :: Curve
  , width :: Double
  , brightness :: Double
  } deriving (Eq, Show)

gesture :: Text -> Source -> Double -> Double -> Gesture
gesture name kind at len = Gesture
  { gestureId = name, group = name, source = kind, start = at, duration = len
  , gain = Constant 1, pan = Constant 0, distance = Constant 1
  , activity = Constant 1, width = 0.75, brightness = 0.5 }

data Scene = Scene
  { seconds :: Double
  , seed :: Word64
  , fieldGain :: Double
  , gestures :: [Gesture]
  } deriving (Eq, Show)

data FieldProblem = FieldProblem Text Text deriving (Eq, Show)

-- | Quantize both endpoints on the same clock. No rounding of a duration
-- followed by a second rounding when placing its neighbour.
data Span = Span !Int !Int Gesture deriving (Eq, Show)
data Plan = Plan !Int !Word64 !Double [Span] deriving (Eq, Show)

frameRate :: Double
frameRate = fromIntegral sampleRate

fieldFrames :: Plan -> Int
fieldFrames (Plan n _ _ _) = n

prepareField :: Scene -> Either [FieldProblem] Plan
prepareField scene
  | null problems = Right (Plan (frame (seconds scene)) (seed scene) (fieldGain scene) (map spanOf gs))
  | otherwise = Left problems
  where
    gs = gestures scene
    frame s = round (s * frameRate)
    spanOf g = Span (frame (start g)) (frame (start g + duration g)) g
    problems =
      range "seconds" 0.01 120 (seconds scene) ++
      range "gain" 0 8 (fieldGain scene) ++
      [FieldProblem "gestures" "Use 1..256 gestures." | null gs || length gs > 256] ++
      [FieldProblem "gestures" "Gesture ids must be unique." |
        Set.size (Set.fromList (map gestureId gs)) /= length gs] ++
      [FieldProblem "gestures" "The sum of gesture durations exceeds 600 seconds." |
        sum (map duration gs) > 600] ++
      concat (zipWith check [0 :: Int ..] gs)
    check i g =
      let path key = "gestures[" <> T.pack (show i) <> "]." <> key
          name key x = [FieldProblem (path key) "Use a name of 1..96 characters." |
                         T.null (T.strip x) || T.length x > 96]
          curve key lo hi (Constant x) = range (path key) lo hi x
          curve key lo hi (Path ps) =
            [FieldProblem (path key) "Use 2..256 points in strictly increasing local seconds." |
              length ps < 2 || length ps > 256 || or (zipWith (>=) (map fst ps) (drop 1 (map fst ps)))] ++
            concat [range (path (key <> ".time")) 0 (duration g) t ++ range (path key) lo hi x | (t,x) <- ps]
      in name "id" (gestureId g) ++ name "group" (group g) ++
         range (path "at") 0 (seconds scene) (start g) ++
         range (path "seconds") 0.01 120 (duration g) ++
         [FieldProblem (path "seconds") "Gesture ends after the scene." |
           start g + duration g > seconds scene + 1e-9] ++
         curve "gain" 0 4 (gain g) ++ curve "pan" (-1) 1 (pan g) ++
         curve "distance" 0.1 100 (distance g) ++ curve "activity" 0 2 (activity g) ++
         range (path "width") 0 1 (width g) ++ range (path "brightness") 0 1 (brightness g) ++
         case source g of
           Resonance hz -> curve "hz" 40 4000 hz
           _ -> []

range :: Text -> Double -> Double -> Double -> [FieldProblem]
range key lo hi x = [FieldProblem key ("Expected a finite value in " <> T.pack (show lo) <>
  ".." <> T.pack (show hi) <> ".") | not (lo <= x && x <= hi)]

fields :: Object -> [Key] -> Parser ()
fields o keys = unless (null extra) (fail ("Unknown fields: " ++ show extra))
  where extra = filter (`notElem` keys) (KM.keys o)

instance FromJSON Curve where
  parseJSON v@(Number _) = Constant <$> parseJSON v
  parseJSON v = Path <$> parseJSON v

instance FromJSON Scene where
  parseJSON = withObject "field scene" $ \o -> do
    fields o ["seconds","seed","gain","gestures"]
    Scene <$> o .: "seconds" <*> o .: "seed" <*> o .:? "gain" .!= 1 <*> o .: "gestures"

instance FromJSON Gesture where
  parseJSON = withObject "field gesture" $ \o -> do
    fields o ["id","group","source","at","seconds","gain","pan","distance","activity","width","brightness","hz"]
    name <- o .: "id"
    tag <- o .: "source" :: Parser Text
    when (tag /= "resonance" && KM.member "hz" o) (fail "hz applies only to resonance")
    kind <- case tag of
      "breaker" -> pure Breaker
      "brook" -> pure Brook
      "rain" -> pure Rain
      "wind" -> pure Wind
      "drop" -> pure Drop
      "wade" -> pure Wade
      "shingle" -> pure Shingle
      "breath" -> pure Breath
      "resonance" -> Resonance <$> o .: "hz"
      _ -> fail ("Unknown field source " ++ T.unpack tag)
    at <- o .:? "at" .!= 0
    len <- o .: "seconds"
    let base = gesture name kind at len
    Gesture name <$> o .:? "group" .!= name <*> pure kind <*> pure at <*> pure len <*>
      o .:? "gain" .!= gain base <*> o .:? "pan" .!= pan base <*>
      o .:? "distance" .!= distance base <*> o .:? "activity" .!= activity base <*>
      o .:? "width" .!= width base <*> o .:? "brightness" .!= brightness base
