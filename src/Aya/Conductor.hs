{-# LANGUAGE OverloadedStrings #-}
module Aya.Conductor
  ( Conductor(..), TempoChange(..), SyncPoint(..), Marker(..), MarkerPosition(..)
  , emptyConductor, conductorSchema, parseTimeRational, timeRationalJSON
  , ConductorError, conductorErrorPath, conductorErrorCode, conductorErrorMessage
  , ScoreBeat, Second, timelineClock
  , Timeline, TimelineSegment(..), ResolvedMarker(..), compileConductor
  , timelineSegments, timelineTempos, timelineFrameTempos, timelineMarkers, resolvedMarkerFrame
  , beatToSeconds, secondsToBeat, beatToFrame, secondsToFrame, frameToBeat, frameToSeconds
  ) where

import Control.Category ((>>>))
import Aya.Time (Clock, Moment(..), advance, coordinate, fromRates, through, inverse, sample, rate)
import Aya.Audio.Types (sampleRate)
import Data.Aeson (FromJSON(..), Key, Object, ToJSON(..), Value(..), withObject, (.=), (.:), (.:?), (.!=), object)
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Parser)
import Data.List (sortOn)
import Data.List.NonEmpty (NonEmpty(..))
import qualified Data.Map.Strict as Map
import Data.Ratio ((%), denominator, numerator)
import Data.Scientific (Scientific, base10Exponent, coefficient, fromFloatDigits, fromRationalRepetendLimited)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Read as Text

data Conductor = Conductor
  { conductorTempos :: [TempoChange]
  , conductorAnchors :: [SyncPoint]
  , conductorMarkers :: [Marker]
  } deriving (Eq, Show)

data TempoChange = TempoChange
  { tempoBeat :: !Rational
  , tempoBpm :: !Rational
  } deriving (Eq, Show)

data SyncPoint = SyncPoint
  { syncBeat :: !Rational
  , syncSeconds :: !Rational
  } deriving (Eq, Show)

data Marker = Marker
  { markerName :: !Text
  , markerPosition :: !MarkerPosition
  } deriving (Eq, Show)

data MarkerPosition = MarkerBeat !Rational | MarkerSeconds !Rational
  deriving (Eq, Show)

emptyConductor :: Conductor
emptyConductor = Conductor [] [] []

conductorSchema :: Value
conductorSchema = object
  [ "usage" .= ("conductor PROJECT.aya [CONDUCTOR.json OUT.aya]" :: Text)
  , "write" .= ("Replace conductor only. Omitted lists reset to empty. Project tempo is the initial BPM." :: Text)
  , "units" .= ("Quarter notes from zero and elapsed seconds. Use decimal values or rational strings." :: Text)
  , "timing" .= ("Anchors fix beat to seconds in increasing order. Each marker uses beat or seconds. Effective BPM must stay within 20..400." :: Text)
  , "maxRowsPerList" .= (4096 :: Int)
  , "empty" .= emptyConductor
  , "example" .= Conductor [TempoChange 4 90] [SyncPoint 2 (6%5)]
      [Marker "Cut" (MarkerSeconds (6%5)), Marker "Answer" (MarkerBeat (13%3))]
  ]

instance ToJSON Conductor where
  toJSON c = object
    [ "tempos" .= conductorTempos c
    , "anchors" .= conductorAnchors c
    , "markers" .= conductorMarkers c
    ]

instance FromJSON Conductor where
  parseJSON = fieldsOf "conductor" ["tempos", "anchors", "markers"] $ \o ->
    Conductor <$> o .:? "tempos" .!= [] <*> o .:? "anchors" .!= [] <*> o .:? "markers" .!= []

instance ToJSON TempoChange where
  toJSON (TempoChange b bpm) = object ["beat" .= timeRationalJSON b, "bpm" .= timeRationalJSON bpm]

instance FromJSON TempoChange where
  parseJSON = fieldsOf "tempo change" ["beat", "bpm"] $ \o ->
    TempoChange <$> timeField "beat" o <*> timeField "bpm" o

instance ToJSON SyncPoint where
  toJSON (SyncPoint b s) = object ["beat" .= timeRationalJSON b, "seconds" .= timeRationalJSON s]

instance FromJSON SyncPoint where
  parseJSON = fieldsOf "sync point" ["beat", "seconds"] $ \o ->
    SyncPoint <$> timeField "beat" o <*> timeField "seconds" o

instance ToJSON Marker where
  toJSON (Marker name position) = object ["name" .= name, positionField position]
    where
      positionField (MarkerBeat b) = "beat" .= timeRationalJSON b
      positionField (MarkerSeconds s) = "seconds" .= timeRationalJSON s

instance FromJSON Marker where
  parseJSON = fieldsOf "marker" ["name", "beat", "seconds"] $ \o -> do
    name <- o .: "name"
    position <- case (KeyMap.member "beat" o, KeyMap.member "seconds" o) of
      (True, False) -> MarkerBeat <$> timeField "beat" o
      (False, True) -> MarkerSeconds <$> timeField "seconds" o
      _ -> fail "A marker needs exactly one of beat or seconds"
    pure (Marker name position)

fieldsOf :: String -> [Key] -> (Object -> Parser a) -> Value -> Parser a
fieldsOf label allowed parse = withObject label $ \o -> do
  case filter (`notElem` allowed) (KeyMap.keys o) of
    [] -> parse o
    unexpected:_ -> fail ("Unknown " ++ label ++ " field " ++ show unexpected)

timeField :: Key -> Object -> Parser Rational
timeField key o = o .: key >>= parseTimeRational (Text.unpack (Key.toText key))

-- Exact decimals are convenient to edit. Fractions carry values such as 1/3
-- without committing the authored clock to a decimal approximation.
timeRationalJSON :: Rational -> Value
timeRationalJSON value = case fromRationalRepetendLimited 24 value of
  Right (decimal, Nothing) | supportedDecimal decimal -> Number decimal
  _ -> String (decimalText (numerator value) <> "/" <> decimalText (denominator value))

parseTimeRational :: String -> Value -> Parser Rational
parseTimeRational label value = case value of
  Number decimal | supportedDecimal decimal -> pure (toRational decimal)
  String fraction -> case Text.splitOn "/" fraction of
    [p, q] | Just n <- readComponent p, Just d <- readComponent q, d > 0 -> pure (n % d)
    _ -> malformed
  _ -> malformed
  where
    malformed = fail (label ++ " needs a bounded decimal or a fraction string with a positive denominator")
    readComponent component
      | Text.length component > 68 = Nothing
      | otherwise = case Text.signed Text.decimal component of
          Right (n, rest) | Text.null rest -> Just n
          _ -> Nothing

supportedDecimal :: Scientific -> Bool
supportedDecimal value =
  base10Exponent value >= -24 && base10Exponent value <= 42
    && abs (coefficient value) <= 10 ^ (66 :: Int)
    && abs (toRational value) <= 10 ^ (42 :: Int)

decimalText :: Show value => value -> Text
decimalText = Text.pack . show

data ConductorError
  = InvalidBaseTempo
  | InvalidLength
  | TooManyRows !Text
  | TooManySegments
  | TempoOutsideSong !Int
  | NonPositiveTempo !Int
  | TempoOrder !Int
  | AnchorOutsideSong !Int
  | AnchorOrder !Int
  | OriginMismatch !Int
  | AnchorTimeOrder !Int
  | NegativeAnchorTime !Int
  | InvalidMarkerName !Int
  | DuplicateMarkerName !Int
  | MarkerOutsideSong !Int !Text
  deriving (Eq, Show)

conductorErrorPath, conductorErrorCode, conductorErrorMessage :: ConductorError -> Text
conductorErrorPath issue = let (path, _, _) = describeError issue in path
conductorErrorCode issue = let (_, code, _) = describeError issue in code
conductorErrorMessage issue = let (_, _, message) = describeError issue in message

describeError :: ConductorError -> (Text, Text, Text)
describeError issue = case issue of
  InvalidBaseTempo -> ("tempo", "tempo-range", "基準テンポには0より大きい有限の値を指定してください。")
  InvalidLength -> ("lengthBeats", "timeline-length", "曲の長さは1サンプル以上、4時間以内にしてください。")
  TooManyRows key -> ("conductor." <> key, "capacity", "各リストは4,096件までです。")
  TooManySegments -> ("conductor", "capacity", "テンポと同期点を合わせた時計の区間は8,192件までです。")
  TempoOutsideSong i -> (field "tempos" i "beat", "outside-song", "テンポ変更の拍は曲の範囲内で指定してください。")
  NonPositiveTempo i -> (field "tempos" i "bpm", "tempo-range", "テンポには0より大きい値を指定してください。")
  TempoOrder i -> (field "tempos" i "beat", "tempo-order", "テンポ変更は重複しない拍順で指定してください。")
  AnchorOutsideSong i -> (field "anchors" i "beat", "outside-song", "同期点の拍は曲の範囲内で指定してください。")
  AnchorOrder i -> (field "anchors" i "beat", "anchor-order", "同期点は重複しない拍順で指定してください。")
  OriginMismatch i -> (field "anchors" i "seconds", "anchor-origin", "先頭の0拍は0秒に固定されています。")
  AnchorTimeOrder i -> (field "anchors" i "seconds", "anchor-time-order", "同期点の秒は拍と同じ順で、重複しない値にしてください。")
  NegativeAnchorTime i -> (field "anchors" i "seconds", "outside-song", "同期点の秒は0以上にしてください。")
  InvalidMarkerName i -> (field "markers" i "name", "marker-name", "マーカー名は空白以外を含む200文字以内で指定してください。")
  DuplicateMarkerName i -> (field "markers" i "name", "duplicate-marker", "マーカー名は重複しないよう指定してください。")
  MarkerOutsideSong i axis -> (field "markers" i axis, "outside-song", "マーカーは曲の始点から終点までに置いてください。")
  where field key i name = "conductor." <> key <> "[" <> decimalText i <> "]." <> name

data TimelineSegment = TimelineSegment
  { segmentBeat :: !Rational
  , segmentSeconds :: !Rational
  , segmentBpm :: !Rational
  } deriving (Eq, Show)

data ResolvedMarker = ResolvedMarker
  { resolvedMarkerName :: !Text
  , resolvedMarkerBeat :: !Rational
  , resolvedMarkerSeconds :: !Rational
  } deriving (Eq, Show)

-- | Units distinguish written beats from seconds before and after fitting
-- the score to picture. Only the first and last escape this module.
data ScoreBeat
data NominalSecond
data Second

-- Preserve authored boundaries for MIDI even where the slope is unchanged.
-- The clock itself forgets those redundant knots.
data Timeline = Timeline
  { clockOf :: !(Clock ScoreBeat Second)
  , authored :: !(NonEmpty TimelineSegment)
  , endFrameOfSong :: !Integer
  , namedMarkers :: [ResolvedMarker]
  } deriving (Eq, Show)

timelineClock :: Timeline -> Clock ScoreBeat Second
timelineClock = clockOf

compileConductor :: Double -> Rational -> Conductor -> Either [ConductorError] Timeline
compileConductor baseBpm endBeat conductor = do
  requireClean [InvalidBaseTempo | isNaN baseBpm || isInfinite baseBpm || baseBpm <= 0]
  requireClean [InvalidLength | endBeat <= 0]
  let tempos = conductorTempos conductor
      anchors = conductorAnchors conductor
      markers = conductorMarkers conductor
  requireClean ([TooManyRows "tempos" | exceeds 4096 tempos]
    ++ [TooManyRows "anchors" | exceeds 4096 anchors] ++ [TooManyRows "markers" | exceeds 4096 markers])
  requireClean (validateTempos endBeat tempos ++ validateAnchors endBeat anchors ++ validateMarkerNames markers)
  let boundaries = Set.fromList (0 : map tempoBeat tempos ++ map syncBeat anchors)
  requireClean [TooManySegments | Set.size boundaries > 8192]
  nominal <- nominalTempo (toRational (fromFloatDigits baseBpm)) tempos
  sync <- syncClock nominal anchors
  let clock = nominal >>> sync
      seconds b = coordinate (advance clock (At b))
      segment b = TimelineSegment b (seconds b) (60 / sample (rate clock) (At b))
      segments = segment 0 :| map segment (Set.toAscList (Set.delete 0 boundaries))
      endSeconds = seconds endBeat
      endFrame = secondsToFrame endSeconds
      timeline = Timeline clock segments endFrame []
  requireClean [InvalidLength | endSeconds > 4 * 60 * 60 || endFrame <= 0]
  requireClean (outsideMarkers endBeat endSeconds markers)
  pure timeline {namedMarkers = sortOn (\m -> (resolvedMarkerSeconds m, resolvedMarkerName m))
    (map (resolveMarker timeline) markers)}
  where
    exceeds limit = not . null . drop limit
    requireClean [] = Right ()
    requireClean errors = Left errors

validateTempos :: Rational -> [TempoChange] -> [ConductorError]
validateTempos endBeat tempos =
  [TempoOutsideSong i | (i, c) <- rows, tempoBeat c < 0 || tempoBeat c > endBeat]
  ++ [NonPositiveTempo i | (i, c) <- rows, tempoBpm c <= 0]
  ++ [TempoOrder i | (i, previous, later) <- adjacent tempos, tempoBeat previous >= tempoBeat later]
  where rows = zip [0..] tempos

validateAnchors :: Rational -> [SyncPoint] -> [ConductorError]
validateAnchors endBeat anchors =
  [AnchorOutsideSong i | (i, p) <- rows, syncBeat p < 0 || syncBeat p > endBeat]
  ++ [OriginMismatch i | (i, p) <- rows, syncBeat p == 0, syncSeconds p /= 0]
  ++ [NegativeAnchorTime i | (i, p) <- rows, syncBeat p > 0, syncSeconds p < 0]
  ++ [AnchorOrder i | (i, previous, later) <- adjacent anchors, syncBeat previous >= syncBeat later]
  ++ [AnchorTimeOrder i | (i, previous, later) <- adjacent anchors, syncSeconds previous >= syncSeconds later]
  ++ [AnchorTimeOrder 0 | p:_ <- [anchors], syncBeat p > 0, syncSeconds p == 0]
  where rows = zip [0..] anchors

adjacent :: [a] -> [(Int, a, a)]
adjacent rows = zip3 [1..] rows (drop 1 rows)

validateMarkerNames :: [Marker] -> [ConductorError]
validateMarkerNames = go Set.empty 0
  where
    go _ _ [] = []
    go seen i (Marker name _ : rest) =
      [InvalidMarkerName i | Text.null (Text.strip name) || Text.length name > 200]
      ++ [DuplicateMarkerName i | Set.member name seen]
      ++ go (Set.insert name seen) (i+1) rest

outsideMarkers :: Rational -> Rational -> [Marker] -> [ConductorError]
outsideMarkers endBeat endSeconds markers = concat
  [case pos of
    MarkerBeat b -> [MarkerOutsideSong i "beat" | b < 0 || b > endBeat]
    MarkerSeconds s -> [MarkerOutsideSong i "seconds" | s < 0 || s > endSeconds]
  | (i, Marker _ pos) <- zip [0..] markers]

resolveMarker :: Timeline -> Marker -> ResolvedMarker
resolveMarker timeline (Marker name position) = case position of
  MarkerBeat b -> ResolvedMarker name b (beatToSeconds timeline b)
  MarkerSeconds s -> ResolvedMarker name (secondsToBeat timeline s) s

nominalTempo :: Rational -> [TempoChange] -> Either [ConductorError] (Clock ScoreBeat NominalSecond)
nominalTempo base changes =
  case fromRates (60 / initial) [(At b,60 / bpm) | TempoChange b bpm <- rest] of
    Left _ -> Left [InvalidBaseTempo]
    Right clock -> Right clock
  where
    (initial,rest) = case changes of
      TempoChange 0 replacement : following -> (replacement,following)
      _ -> (base,changes)

syncClock :: Clock ScoreBeat NominalSecond -> [SyncPoint]
          -> Either [ConductorError] (Clock NominalSecond Second)
syncClock nominal anchors =
  case through [(advance nominal (At b), At s) | SyncPoint b s <- anchors, b /= 0] of
    Left _ -> Left [AnchorTimeOrder 0]
    Right clock -> Right clock

timelineSegments :: Timeline -> [TimelineSegment]
timelineSegments timeline = let x :| xs = authored timeline in x : xs

timelineTempos :: Timeline -> [(Rational, Rational)]
timelineTempos = map (\s -> (segmentBeat s, segmentBpm s)) . timelineSegments

-- Sampled tempo is right-continuous and changes only inside the song.
-- When two boundaries quantize to one frame, the later boundary wins.
timelineFrameTempos :: Timeline -> NonEmpty (Integer, Rational)
timelineFrameTempos timeline = (0, initial) :| changes initial later
  where
    quantized = Map.fromList [(secondsToFrame (segmentSeconds s), segmentBpm s) | s <- timelineSegments timeline]
    (beforeEnd, _) = Map.split (endFrameOfSong timeline) quantized
    (_, atZero, afterZero) = Map.splitLookup 0 beforeEnd
    firstSegment :| _ = authored timeline
    initial = maybe (segmentBpm firstSegment) id atZero
    later = Map.toAscList afterZero
    changes _ [] = []
    changes previous (entry@(_, bpm):rest)
      | previous == bpm = changes previous rest
      | otherwise = entry : changes bpm rest

timelineMarkers :: Timeline -> [ResolvedMarker]
timelineMarkers = namedMarkers

resolvedMarkerFrame :: ResolvedMarker -> Integer
resolvedMarkerFrame = secondsToFrame . resolvedMarkerSeconds

beatToSeconds :: Timeline -> Rational -> Rational
beatToSeconds timeline = coordinate . advance (timelineClock timeline) . At

secondsToBeat :: Timeline -> Rational -> Rational
secondsToBeat timeline = coordinate . advance (inverse (timelineClock timeline)) . At

beatToFrame :: Timeline -> Rational -> Integer
beatToFrame timeline = secondsToFrame . beatToSeconds timeline

secondsToFrame :: Rational -> Integer
secondsToFrame seconds = round (seconds * fromIntegral sampleRate)

frameToBeat :: Integral frame => Timeline -> frame -> Rational
frameToBeat timeline = secondsToBeat timeline . frameToSeconds

frameToSeconds :: Integral frame => frame -> Rational
frameToSeconds frame = toInteger frame % fromIntegral sampleRate
