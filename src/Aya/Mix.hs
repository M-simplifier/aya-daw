{-# LANGUAGE OverloadedStrings #-}
-- | Explicit project codec. The signal package deliberately has no Aeson
-- dependency and its types need no orphan instances here.
module Aya.Mix (module Aya.Audio.Mix, mixerJSON, mixerSchema, parseMixer) where

import Aya.Audio.Mix
import Data.Aeson (FromJSON, Key, Object, Value(Null), object, withArray, withObject, (.:), (.:!), (.!=), (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (JSONPathElement(..), Pair, Parser, (<?>), parseEither)
import Data.Text (Text)
import qualified Data.Vector as Vector

-- Missing fields have defaults. Explicit null and misspelled parameters
-- fail instead of silently changing the sound of an imported project.
known :: Object -> [Key] -> Parser ()
known o fields = case filter (`notElem` fields) (KeyMap.keys o) of
  [] -> case [k | (k,Null) <- KeyMap.toList o] of
    [] -> pure ()
    key:_ -> fail ("Mixer field may not be null: " ++ show key)
  key:_ -> fail ("Unknown mixer field " ++ show key)

objects :: Object -> Key -> (Value -> Parser a) -> Parser [a]
objects o name parse = case KeyMap.lookup name o of
  Nothing -> pure []
  Just value -> withArray "mixer entries" each value <?> Key name
  where each = fmap Vector.toList . Vector.imapM (\i item -> parse item <?> Index i)

parseMixer :: Value -> Parser Mixer
parseMixer = withObject "mixer" $ \o -> do
  known o ["tracks", "buses", "master"]
  Mixer <$> objects o "tracks" parseStrip <*> objects o "buses" parseStrip <*> objects o "master" parseInsert

parseStrip :: Value -> Parser Strip
parseStrip = withObject "channel" $ \o -> do
  known o ["id","output","gain","pan","width","mute","sends","inserts"]
  Strip <$> o .: "id" <*> o .:! "output" .!= "master" <*> o .:! "gain" .!= 1
        <*> o .:! "pan" .!= 0 <*> o .:! "width" .!= 1 <*> o .:! "mute" .!= False
        <*> objects o "sends" parseSend <*> objects o "inserts" parseInsert

parseSend :: Value -> Parser Send
parseSend = withObject "send" $ \o -> do
  known o ["to","gain","pre"]
  Send <$> o .: "to" <*> o .:! "gain" .!= 0.25 <*> o .:! "pre" .!= False

optional :: FromJSON a => Object -> Key -> a -> Parser a
optional o name fallback = o .:! name .!= fallback

parseInsert :: Value -> Parser Insert
parseInsert = withObject "insert" $ \o -> do
  let allow keys = known o ("type":"id":"bypass":keys)
      readWith = optional o
      hz = readWith "hz" 1000
      q = readWith "q" 1
      db = readWith "gainDb" 0
      pass build = allow ["hz","q"] >> build <$> hz <*> readWith "q" 0.707
      shelf build = allow ["hz","gainDb"] >> build <$> hz <*> db
      mkDetector threshold attack release =
        Detector <$> o .:! "key" <*> readWith "thresholdDb" threshold
          <*> readWith "attackMs" attack <*> readWith "releaseMs" release
      detectorFields = ["key","thresholdDb","attackMs","releaseMs"]
  kind <- o .: "type" :: Parser Text
  effect <- case kind of
    "highpass" -> pass Highpass
    "lowpass" -> pass Lowpass
    "eq" -> allow ["hz","q","gainDb"] >> Peak <$> hz <*> q <*> db
    "lowShelf" -> shelf LowShelf
    "highShelf" -> shelf HighShelf
    "compressor" -> do
      allow (detectorFields ++ ["ratio","kneeDb","makeupDb","mix"])
      Compressor <$> mkDetector (-18) 8 100
        <*> (Compression <$> readWith "ratio" 4 <*> readWith "kneeDb" 6
                         <*> readWith "makeupDb" 0 <*> readWith "mix" 1)
    "dynamicEq" -> do
      allow (detectorFields ++ ["hz","q","depthDb"])
      DynamicEq <$> mkDetector (-24) 5 140
        <*> (Dip <$> readWith "hz" 1600 <*> q <*> readWith "depthDb" 6)
    "reverb" -> do
      allow ["decay","size","damping","preDelayMs","mix"]
      Reverb <$> (Room <$> readWith "decay" 1.8 <*> readWith "size" 1 <*> readWith "damping" 0.45
                       <*> readWith "preDelayMs" 12 <*> readWith "mix" 0.22)
    "delay" -> do
      allow ["ms","feedback","pingPong","damping","mix"]
      Delay <$> (Echo <$> readWith "ms" 375 <*> readWith "feedback" 0.35 <*> readWith "pingPong" 1
                      <*> readWith "damping" 0.2 <*> readWith "mix" 0.25)
    "saturator" -> allow ["driveDb","mix"] >> Saturator <$> readWith "driveDb" 6 <*> readWith "mix" 1
    "limiter" -> allow ["ceilingDb","releaseMs"] >> Limiter <$> readWith "ceilingDb" (-1) <*> readWith "releaseMs" 80
    _ -> fail ("Unknown mixer processor " ++ show kind)
  Insert <$> o .:! "id" <*> o .:! "bypass" .!= False <*> pure effect

-- Route the catalogue through the same codec as projects. Each example
-- carries every numeric control and its actual default, including wet mix.
mixerSchema :: Value
mixerSchema = object
  [ "usage" .= ("mixer PROJECT.aya [MIXER.json OUT.aya]" :: Text)
  , "write" .= ("Replace the mixer section. Omitted lists reset to empty. Use track IDs from inspect. {} restores direct sum." :: Text)
  , "limits" .= object ["tracks" .= maxMixTracks, "buses" .= maxMixBuses,
      "sends" .= maxSends, "inserts" .= maxInserts, "spatial" .= maxSpatial]
  , "routing" .= ("Tracks feed buses or master. Bus outputs, sends and sidechains must form an acyclic graph. Add an optional key source ID to compressor or dynamicEq." :: Text)
  , "strip" .= stripJSON (defaultStrip "track-id")
  , "send" .= object ["to" .= ("bus-id" :: Text), "pre" .= False, "gain" .= (0.25 :: Double)]
  , "processorDefaults" .= map template types
  , "example" .= mixerJSON (defaultMixer { mixMaster = [Insert Nothing False (Limiter (-1) 80)] })
  ]
  where
    types :: [Text]
    types = ["highpass","lowpass","eq","lowShelf","highShelf","compressor","dynamicEq",
             "reverb","delay","saturator","limiter"]
    template name = case parseEither parseInsert (object ["type" .= name]) of
      Right item -> insertJSON item
      Left message -> object ["type" .= name, "error" .= message]

mixerJSON :: Mixer -> Value
mixerJSON m = object ["tracks" .= map stripJSON (mixTracks m)
                     ,"buses" .= map stripJSON (mixBuses m)
                     ,"master" .= map insertJSON (mixMaster m)]

stripJSON :: Strip -> Value
stripJSON s = object
  [ "id" .= stripId s, "output" .= stripOutput s, "gain" .= stripGain s
  , "pan" .= stripPan s, "width" .= stripWidth s, "mute" .= stripMute s
  , "sends" .= map sendJSON (stripSends s), "inserts" .= map insertJSON (stripInserts s) ]
  where sendJSON entry = object ["to" .= sendTo entry, "gain" .= sendGain entry, "pre" .= sendPre entry]

insertJSON :: Insert -> Value
insertJSON entry = object $ ["id" .= name | Just name <- [insertId entry]]
  ++ ["bypass" .= insertBypass entry] ++ processorFields (insertProcessor entry)

processorFields :: Processor -> [Pair]
processorFields p = case p of
  Highpass hz q -> [kind "highpass","hz" .= hz,"q" .= q]
  Lowpass hz q -> [kind "lowpass","hz" .= hz,"q" .= q]
  Peak hz q db -> [kind "eq","hz" .= hz,"q" .= q,"gainDb" .= db]
  LowShelf hz db -> [kind "lowShelf","hz" .= hz,"gainDb" .= db]
  HighShelf hz db -> [kind "highShelf","hz" .= hz,"gainDb" .= db]
  Compressor detector (Compression ratio knee makeup wet) ->
    [kind "compressor","ratio" .= ratio,"kneeDb" .= knee,"makeupDb" .= makeup,"mix" .= wet]
      ++ detectorFields detector
  DynamicEq detector (Dip hz q depth) ->
    [kind "dynamicEq","hz" .= hz,"q" .= q,"depthDb" .= depth] ++ detectorFields detector
  Reverb (Room decay size damping pre wet) ->
    [kind "reverb","decay" .= decay,"size" .= size,"damping" .= damping,"preDelayMs" .= pre,"mix" .= wet]
  Delay (Echo ms feedback cross damping wet) ->
    [kind "delay","ms" .= ms,"feedback" .= feedback,"pingPong" .= cross,"damping" .= damping,"mix" .= wet]
  Saturator drive wet -> [kind "saturator","driveDb" .= drive,"mix" .= wet]
  Limiter limit release -> [kind "limiter","ceilingDb" .= limit,"releaseMs" .= release]
  where
    kind name = "type" .= (name :: Text)
    detectorFields (Detector key threshold attack release) =
      ["key" .= name | Just name <- [key]]
      ++ ["thresholdDb" .= threshold,"attackMs" .= attack,"releaseMs" .= release]
