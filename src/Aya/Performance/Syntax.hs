{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The portable score for a performance. These are input values, including
-- unchecked ones. 'Aya.Performance.perform' admits them against the base song.
module Aya.Performance.Syntax
  ( PerformanceRules(..), Rule(..), Pick(..), Curve(..), Recall(..), Order(..)
  , PerformanceEvents(..), Event(..), EventName(..), EventTime(..)
  , performSchema, maxRules, maxEvents, maxRecall
  ) where

import Aya.Conductor (parseTimeRational, timeRationalJSON)
import Aya.Project (Beat, Id(..), beat)
import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.Types (JSONPathElement(..), Pair, Parser)
import Data.Aeson.KeyMap qualified as Fields
import Data.Int (Int64)
import Data.Text (Text)
import Data.Vector qualified as Vector

newtype EventName = EventName { unEventName :: Text }
  deriving stock (Eq, Ord, Show)
  deriving newtype (FromJSON, ToJSON)

data EventTime = AtFrame Int64 | AtSecond Rational | AtBeat Beat | AtMarker Text
  deriving (Eq, Show)

data Event = Event
  { eventName :: EventName
  , eventTime :: EventTime
  , eventValue :: Double
  , eventPan :: Maybe Double
  } deriving (Eq, Show)

newtype PerformanceEvents = PerformanceEvents { performanceEvents :: [Event] }
  deriving (Eq, Show)

-- | The endpoints of a linear map from event value to parameter.
data Curve = Fixed Double | Ramp Double Double deriving (Eq, Show)

data Pick = Phrase | ByValue | InTurn deriving (Eq, Show)

data Order = Forward | Backward deriving (Eq, Show)

data Recall = Recall
  { recallFrom :: EventName
  , recallLimit :: Int
  , recallFitBeats :: Beat
  , recallOrder :: Order
  } deriving (Eq, Show)

data Rule = Rule
  { ruleId :: Id
  , ruleOn :: EventName
  , ruleTrack :: Id
  , rulePattern :: Id
  , rulePick :: Pick
  , ruleDelayBeats :: Beat
  , ruleTranspose :: Curve
  , ruleGain :: Curve
  , ruleStretch :: Curve
  , rulePan :: Maybe Curve
  , ruleRecall :: Maybe Recall
  } deriving (Eq, Show)

data PerformanceRules = PerformanceRules
  { performanceRules :: [Rule]
  , silenceOn :: Maybe EventName
  } deriving (Eq, Show)

maxRules, maxEvents, maxRecall :: Int
maxRules = 64
maxEvents = 32768
maxRecall = 256

instance FromJSON PerformanceRules where
  parseJSON = strictObject "performance rules" ["version","rules","silenceOn"] $ \o -> do
    versionOne o
    PerformanceRules <$> boundedList o "rules" maxRules <*> o .:! "silenceOn"

instance ToJSON PerformanceRules where
  toJSON rules = object $ ["version" .= (1 :: Int), "rules" .= performanceRules rules]
    ++ optional "silenceOn" (silenceOn rules)

instance FromJSON PerformanceEvents where
  parseJSON = strictObject "performance events" ["version","events"] $ \o -> do
    versionOne o
    PerformanceEvents <$> boundedList o "events" maxEvents

instance ToJSON PerformanceEvents where
  toJSON events = object ["version" .= (1 :: Int), "events" .= performanceEvents events]

instance FromJSON Event where
  parseJSON = strictObject "event" ("name" : timeKeys ++ ["value","pan"]) $ \o -> do
    position <- case filter (\key -> Fields.member key o) timeKeys of
      ["frame"] -> AtFrame <$> o .: "frame"
      ["second"] -> AtSecond <$> timeField o "second"
      ["beat"] -> AtBeat . beat <$> timeField o "beat"
      ["marker"] -> AtMarker <$> o .: "marker"
      _ -> fail "Specify exactly one of frame, second, beat or marker"
    Event <$> o .: "name" <*> pure position <*> o .:! "value" .!= 1 <*> o .:! "pan"

instance ToJSON Event where
  toJSON e = object $ ["name" .= eventName e, "value" .= eventValue e, position]
    ++ optional "pan" (eventPan e)
    where
      position = case eventTime e of
        AtFrame f -> "frame" .= f
        AtSecond s -> "second" .= timeRationalJSON s
        AtBeat b -> "beat" .= timeRationalJSON (toRational b)
        AtMarker name -> "marker" .= name

instance FromJSON Curve where
  parseJSON (Array endpoints) = case Vector.toList endpoints of
    [a,b] -> Ramp <$> parseJSON a <*> parseJSON b
    _ -> fail "Expected [valueAtZero, valueAtOne]"
  parseJSON x = Fixed <$> parseJSON x

instance ToJSON Curve where
  toJSON (Fixed x) = toJSON x
  toJSON (Ramp a b) = toJSON [a,b]

instance FromJSON Pick where
  parseJSON = withText "pick" $ \t -> case t of
    "phrase" -> pure Phrase
    "value" -> pure ByValue
    "cycle" -> pure InTurn
    _ -> fail "Expected phrase, value or cycle"

instance ToJSON Pick where
  toJSON Phrase = String "phrase"
  toJSON ByValue = String "value"
  toJSON InTurn = String "cycle"

instance FromJSON Order where
  parseJSON = withText "order" $ \t -> case t of
    "forward" -> pure Forward
    "reverse" -> pure Backward
    _ -> fail "Expected forward or reverse"

instance ToJSON Order where
  toJSON Forward = String "forward"
  toJSON Backward = String "reverse"

instance FromJSON Recall where
  parseJSON = strictObject "recall" (recallKeys ++ ["order"]) $ \o ->
    Recall <$> o .: "from" <*> o .: "limit" <*> (beat <$> timeField o "fitBeats")
      <*> o .:! "order" .!= Forward

instance ToJSON Recall where
  toJSON r = object
    [ "from" .= recallFrom r, "limit" .= recallLimit r
    , "fitBeats" .= timeRationalJSON (toRational (recallFitBeats r)), "order" .= recallOrder r
    ]

instance FromJSON Rule where
  parseJSON = strictObject "rule" (ruleKeys ++ extraKeys) $ \o -> do
    delay <- if Fields.member "delayBeats" o then beat <$> timeField o "delayBeats" else pure 0
    Rule <$> o .: "id" <*> o .: "on" <*> o .: "track" <*> o .: "pattern"
      <*> o .:! "pick" .!= Phrase <*> pure delay
      <*> o .:! "transpose" .!= Fixed 0 <*> o .:! "gain" .!= Fixed 1
      <*> o .:! "stretch" .!= Fixed 1 <*> o .:! "pan" <*> o .:! "recall"

instance ToJSON Rule where
  toJSON r = object $
    [ "id" .= ruleId r, "on" .= ruleOn r, "track" .= ruleTrack r, "pattern" .= rulePattern r
    , "pick" .= rulePick r, "delayBeats" .= timeRationalJSON (toRational (ruleDelayBeats r))
    , "transpose" .= ruleTranspose r, "gain" .= ruleGain r, "stretch" .= ruleStretch r
    ] ++ optional "pan" (rulePan r) ++ optional "recall" (ruleRecall r)

timeKeys, ruleKeys, extraKeys, recallKeys :: [Key]
timeKeys = ["frame","second","beat","marker"]
ruleKeys = ["id","on","track","pattern"]
extraKeys = ["pick","delayBeats","transpose","gain","stretch","pan","recall"]
recallKeys = ["from","limit","fitBeats"]

timeField :: Object -> Key -> Parser Rational
timeField o key = do
  value <- o .: key
  parseTimeRational "performance time" value <?> Key key

optional :: ToJSON a => Key -> Maybe a -> [Pair]
optional k = maybe [] (\x -> [k .= x])

versionOne :: Object -> Parser ()
versionOne o = do
  v <- o .: "version"
  unless (v == (1 :: Int)) (fail "Expected version 1" <?> Key "version")

strictObject :: String -> [Key] -> (Object -> Parser a) -> Value -> Parser a
strictObject label allowed parse = withObject label $ \o ->
  case filter (`notElem` allowed) (Fields.keys o) of
    [] -> parse o
    key:_ -> fail "Unknown field" <?> Key key

boundedList :: FromJSON a => Object -> Key -> Int -> Parser [a]
boundedList o key limit = do
  value <- o .: key
  let items xs = do
        when (Vector.length xs > limit) (fail ("Expected at most " <> show limit <> " items"))
        traverse (\(i,x) -> parseJSON x <?> Index i) (zip [0..] (Vector.toList xs))
  withArray "list" items value <?> Key key

-- | The example uses the IDs from the built-in score schema example.
performSchema :: Value
performSchema = object
  [ "version" .= (1 :: Int)
  , "rules" .= (["version","rules"] :: [Text])
  , "optionalRules" .= ["silenceOn" :: Text]
  , "rule" .= ruleKeys, "optionalRule" .= extraKeys
  , "events" .= (["version","events"] :: [Text])
  , "event" .= ["name" :: Text], "exactlyOneTime" .= timeKeys
  , "optionalEvent" .= ["value" :: Text, "pan"]
  , "recall" .= recallKeys, "optionalRecall" .= ["order" :: Text]
  , "pick" .= [Phrase,ByValue,InTurn], "order" .= [Forward,Backward]
  , "limits" .= object ["rules" .= maxRules, "events" .= maxEvents, "recall" .= maxRecall]
  , "curves" .= object
      [ "form" .= ("number or [atValue0, atValue1], linear interpolation" :: Text)
      , "transpose" .= [(-96) :: Int,96], "gain" .= [0 :: Int,2]
      , "stretch" .= [0.0625 :: Double,16], "pan" .= [(-1) :: Int,1]
      ]
  , "example" .= object ["rules" .= rules, "events" .= events]
  ]
  where
    hit = EventName "step"
    home = EventName "home"
    seed = Rule (Id "step") hit (Id "lead") (Id "motif") ByValue 0
      (Fixed 12) (Ramp 0.5 1) (Fixed 1) Nothing Nothing
    rules = PerformanceRules
      [seed, seed { ruleId = Id "answer", ruleOn = home, rulePan = Just (Fixed 0)
                  , ruleRecall = Just (Recall hit 8 2 Forward) }] Nothing
    events = PerformanceEvents
      [ Event hit (AtBeat 1) 0.2 (Just (-1)), Event hit (AtFrame 60000) 0.8 (Just 1)
      , Event home (AtSecond 2) 1 Nothing ]
