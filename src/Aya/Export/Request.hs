{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Export.Request
  ( ExportRequest(..), ExportMode(..), WaveFormat(..), TimeUnit(..), RangeSpec(..)
  , Position(..), ContextSpec(..), TailSpec(..), TargetSpec(..), MarkerSpec(..)
  , Layer(..), maxLayers, defaultExport, exportSchema, fields, rangeSchema, tailSchema
  , parseCoordinate, coordinateSchema, units, record, enum, identifier
  ) where

import Aya.Audio.Types (Frame)
import Aya.Conductor (parseTimeRational, timeRationalJSON)
import Data.Aeson
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Pair, Parser)
import Data.Text (Text)
import qualified Data.Text as Text

data ExportMode = ProjectMode | RangeMode | LoopMode deriving stock (Eq, Show)
data WaveFormat = PCM16 | PCM24 | Float32 deriving stock (Eq, Show)
data TimeUnit = Beats | Seconds | Frames deriving stock (Eq, Show)

data Position = Position TimeUnit Rational deriving stock (Eq, Show)
data RangeSpec = RangeSpec TimeUnit Rational Rational deriving stock (Eq, Show)
data ContextSpec = ContextSpec Frame Frame deriving stock (Eq, Show)
data TailSpec = TailSpec (Maybe Frame) (Maybe Frame) deriving stock (Eq, Show)
data TargetSpec = MasterTarget | Tracks | Buses | TrackTarget Text | BusTarget Text
  deriving stock (Eq, Show)
data MarkerSpec = MarkerSpec Text Position deriving stock (Eq, Show)

-- The order is musical. Each new level adds a disjoint set of tracks to
-- the preceding arrangement, retaining the history of all shared effects.
data Layer = Layer { layerId :: Text, layerTracks :: [Text] }
  deriving stock (Eq, Show)

maxLayers :: Int
maxLayers = 8

data ExportRequest = ExportRequest
  { requestMode :: ExportMode
  , requestFormat :: WaveFormat
  , requestRange :: Maybe RangeSpec
  , requestContext :: Maybe ContextSpec
  , requestTail :: Maybe TailSpec
  , requestTargets :: [TargetSpec]
  , requestMarkers :: [MarkerSpec]
  , requestLayers :: [Layer]
  } deriving stock (Eq, Show)

defaultExport :: ExportRequest
defaultExport = ExportRequest ProjectMode PCM24 Nothing Nothing Nothing [MasterTarget] [] []

modes :: [(Text, ExportMode)]
modes = [("project", ProjectMode), ("range", RangeMode), ("loop", LoopMode)]

formats :: [(Text, WaveFormat)]
formats = [("pcm16", PCM16), ("pcm24", PCM24), ("float32", Float32)]

units :: [(Text, TimeUnit)]
units = [("beats", Beats), ("seconds", Seconds), ("frames", Frames)]

parseEnum :: String -> [(Text, a)] -> Value -> Parser a
parseEnum label choices = withText label $ \name ->
  maybe (fail (label ++ " must be one of " ++ Text.unpack (Text.intercalate ", " (map fst choices))))
    pure (lookup name choices)

instance FromJSON ExportMode where parseJSON = parseEnum "mode" modes
instance ToJSON ExportMode where
  toJSON ProjectMode = String "project"
  toJSON RangeMode = String "range"
  toJSON LoopMode = String "loop"

instance FromJSON WaveFormat where parseJSON = parseEnum "format" formats
instance ToJSON WaveFormat where
  toJSON PCM16 = String "pcm16"
  toJSON PCM24 = String "pcm24"
  toJSON Float32 = String "float32"

instance FromJSON TimeUnit where parseJSON = parseEnum "time unit" units
instance ToJSON TimeUnit where
  toJSON Beats = String "beats"
  toJSON Seconds = String "seconds"
  toJSON Frames = String "frames"

instance FromJSON Position where
  parseJSON = fields "marker position" ["unit", "value"] $ \o -> do
    unit <- o .: "unit"
    Position unit <$> coordinate unit o "value"
instance ToJSON Position where
  toJSON (Position unit value) = object ["unit" .= unit, "value" .= timeRationalJSON value]

instance FromJSON RangeSpec where
  parseJSON = fields "export range" ["unit", "start", "end"] $ \o -> do
    unit <- o .: "unit"
    RangeSpec unit <$> coordinate unit o "start" <*> coordinate unit o "end"
instance ToJSON RangeSpec where
  toJSON (RangeSpec unit start end) = object
    ["unit" .= unit, "start" .= timeRationalJSON start, "end" .= timeRationalJSON end]

instance FromJSON ContextSpec where
  parseJSON = fields "export context" ["beforeFrames", "afterFrames"] $ \o ->
    ContextSpec <$> o .:! "beforeFrames" .!= 0 <*> o .:! "afterFrames" .!= 0
instance ToJSON ContextSpec where
  toJSON (ContextSpec before after) = object ["beforeFrames" .= before, "afterFrames" .= after]

instance FromJSON TailSpec where
  parseJSON = fields "loop tail" ["frames", "fadeFrames"] $ \o ->
    TailSpec <$> o .:! "frames" <*> o .:! "fadeFrames"
instance ToJSON TailSpec where
  toJSON (TailSpec frames fade) = object $
    maybe [] (\n -> ["frames" .= n]) frames ++ maybe [] (\n -> ["fadeFrames" .= n]) fade

instance FromJSON TargetSpec where
  parseJSON = fields "export target" ["kind", "id"] $ \o -> do
    kind <- o .: "kind" :: Parser Text
    case kind of
      "master" -> group o MasterTarget
      "tracks" -> group o Tracks
      "buses" -> group o Buses
      "track" -> TrackTarget <$> o .: "id"
      "bus" -> BusTarget <$> o .: "id"
      _ -> fail "Target kind must be master, tracks, buses, track or bus"
    where
      group o spec
        | KeyMap.member "id" o = fail "Group and master targets do not take an id"
        | otherwise = pure spec
instance ToJSON TargetSpec where
  toJSON MasterTarget = object ["kind" .= ("master" :: Text)]
  toJSON Tracks = object ["kind" .= ("tracks" :: Text)]
  toJSON Buses = object ["kind" .= ("buses" :: Text)]
  toJSON (TrackTarget ident) = object ["kind" .= ("track" :: Text), "id" .= ident]
  toJSON (BusTarget ident) = object ["kind" .= ("bus" :: Text), "id" .= ident]

instance FromJSON MarkerSpec where
  parseJSON = fields "export marker" ["id", "time"] $ \o ->
    MarkerSpec <$> o .: "id" <*> o .: "time"
instance ToJSON MarkerSpec where
  toJSON (MarkerSpec ident time) = object ["id" .= ident, "time" .= time]

instance FromJSON Layer where
  parseJSON = fields "arrangement layer" ["id","tracks"] $ \o -> Layer <$> o .: "id" <*> o .: "tracks"

instance ToJSON Layer where
  toJSON layer = object ["id" .= layerId layer, "tracks" .= layerTracks layer]

instance FromJSON ExportRequest where
  parseJSON = fields "export request" ["mode", "format", "range", "context", "loopTail", "targets", "markers", "layers"] $ \o ->
    ExportRequest <$> o .:! "mode" .!= requestMode defaultExport
      <*> o .:! "format" .!= requestFormat defaultExport
      <*> o .:! "range" <*> o .:! "context" <*> o .:! "loopTail"
      <*> o .:! "targets" .!= requestTargets defaultExport <*> o .:! "markers" .!= []
      <*> o .:! "layers" .!= []
instance ToJSON ExportRequest where
  toJSON request = object $
    [ "mode" .= requestMode request, "format" .= requestFormat request
    , "targets" .= requestTargets request, "markers" .= requestMarkers request
    ] ++ maybe [] (\range -> ["range" .= range]) (requestRange request)
      ++ maybe [] (\context -> ["context" .= context]) (requestContext request)
      ++ maybe [] (\tailSpec -> ["loopTail" .= tailSpec]) (requestTail request)
      ++ ["layers" .= requestLayers request | not (null (requestLayers request))]

fields :: String -> [Key] -> (Object -> Parser a) -> Value -> Parser a
fields label allowed parse = withObject label $ \o -> case filter (`notElem` allowed) (KeyMap.keys o) of
  [] -> parse o
  unknown -> fail ("Unexpected " ++ label ++ " field(s): " ++ Text.unpack (Text.intercalate ", " (map Key.toText unknown)))

coordinate :: TimeUnit -> Object -> Key -> Parser Rational
coordinate unit o key = o .: key >>= parseCoordinate unit key

parseCoordinate :: TimeUnit -> Key -> Value -> Parser Rational
parseCoordinate unit key value =
  case (unit, value) of
    (Frames, String _) -> fail (Key.toString key ++ " must be a JSON number in frames")
    _ -> parseTimeRational (Key.toString key) value

frame :: Value
frame = object ["type" .= ("integer" :: Text), "minimum" .= (0 :: Int)]

number :: Value
number = object ["type" .= ("number" :: Text), "minimum" .= (0 :: Int)]

fraction :: Value
fraction = object ["type" .= ("string" :: Text), "pattern" .= ("^[+]?[0-9]+/[+]?[0-9]+$" :: Text)]

rational :: Value
rational = object ["oneOf" .= [number, fraction]]

identifier :: Value
identifier = object ["type" .= ("string" :: Text), "minLength" .= (1 :: Int)]

enum :: [Text] -> Value
enum values = object ["enum" .= (values :: [Text])]

record :: [Text] -> [Pair] -> Value
record required props = object
  [ "type" .= ("object" :: Text), "additionalProperties" .= False
  , "required" .= (required :: [Text]), "properties" .= object props
  ]

timeObject :: [Key] -> Value
timeObject keys = object ["oneOf" .=
  [ record ("unit" : map Key.toText keys) ("unit" .= enum [unit] : [key .= coordinateSchema kind | key <- keys])
  | (unit, kind) <- units
  ]]

coordinateSchema :: TimeUnit -> Value
coordinateSchema Frames = frame
coordinateSchema _ = rational

rangeSchema, tailSchema :: Value
rangeSchema = timeObject ["start", "end"]
tailSchema = record [] ["frames" .= frame, "fadeFrames" .= frame]

exportSchema :: Value
exportSchema = object
  [ "$schema" .= ("https://json-schema.org/draft/2020-12/schema" :: Text)
  , "title" .= ("Aya export request" :: Text), "type" .= ("object" :: Text)
  , "additionalProperties" .= False
  , "properties" .= object
      [ "mode" .= enum (map fst modes), "format" .= enum (map fst formats)
      , "range" .= rangeSchema
      , "context" .= record [] ["beforeFrames" .= frame, "afterFrames" .= frame]
      , "loopTail" .= tailSchema
      , "targets" .= object ["type" .= ("array" :: Text), "minItems" .= (1 :: Int), "items" .= target]
      , "markers" .= object ["type" .= ("array" :: Text), "items" .= marker]
      , "layers" .= object ["type" .= ("array" :: Text), "maxItems" .= maxLayers
          , "description" .= ("Ordered disjoint track groups. Select float32 and include master. Play base.wav plus a prefix of the difference layers at unity." :: Text)
          , "items" .= record ["id","tracks"] ["id" .= identifier, "tracks" .= object
              ["type" .= ("array" :: Text), "items" .= identifier, "minItems" .= (1 :: Int), "uniqueItems" .= True]]]
      ]
  , "allOf" .=
      [ rule "project" [] ["range", "context", "loopTail"]
      , rule "range" ["range"] ["loopTail"]
      , rule "loop" [] ["context"]
      ]
  , "examples" .= [toJSON defaultExport]
  ]
  where
    marker = record ["id", "time"] ["id" .= identifier, "time" .= timeObject ["value"]]
    target = object ["oneOf" .=
      [ record ["kind"] ["kind" .= enum ["master", "tracks", "buses"]]
      , record ["kind", "id"] ["kind" .= enum ["track", "bus"], "id" .= identifier]
      ]]
    rule mode required forbidden = object
      [ "if" .= object (["properties" .= object ["mode" .= enum [mode]]] ++
          ["required" .= (["mode"] :: [Text]) | mode /= "project"])
      , "then" .= object ["required" .= (required :: [Text]), "not" .= object
          ["anyOf" .= [object ["required" .= [field]] | field <- forbidden :: [Text]]]]
      ]
