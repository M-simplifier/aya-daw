{-# LANGUAGE OverloadedStrings #-}
module Score (Score(..), AssetSource(..), ProjectFile(..), scoreSchema) where

import Aya.Project
import Control.Monad (unless, when)
import Data.Aeson
import qualified Data.Aeson.KeyMap as Keys
import Data.Aeson.Types (JSONPathElement(..), Parser)
import Data.Char (isHexDigit)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Scientific (toRealFloat)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector as Vector
import System.FilePath (isRelative, isValid, takeDrive, takeFileName)

data Score = Score Project [AssetSource]

data AssetSource = AssetSource
  { sourceId :: Id
  , sourceFile :: FilePath
  , sourceName :: Text
  }

-- The browser saves an envelope and also accepts the bare project examples.
newtype ProjectFile = ProjectFile Project

instance FromJSON ProjectFile where
  parseJSON = withObject "Aya project" $ \fields -> case Keys.lookup "project" fields of
    Nothing -> ProjectFile <$> parseJSON (Object fields)
    Just _ -> do
      format <- fields .: "format"
      unless (format == ("Aya" :: Text)) (fail "Expected an Aya project file")
      version <- fields .: "version"
      unless (version == (1 :: Int)) (fail "Supported Aya project file version is 1")
      ProjectFile <$> fields .: "project"

instance ToJSON ProjectFile where
  toJSON (ProjectFile project) = object
    ["format" .= ("Aya" :: Text), "version" .= (1 :: Int), "project" .= project]

instance FromJSON Score where
  parseJSON = strictObject "score" scoreKeys $ \fields -> do
    version <- fields .: "version"
    unless (version == (1 :: Int)) (fail "Supported score version is 1" <?> Key "version")
    meter <- fields .: "beatsPerBar"
    unless (meter == (4 :: Int)) (fail "Score version 1 uses 4 beats per bar" <?> Key "beatsPerBar")
    bars <- fields .: "bars"
    unless (bars >= (1 :: Int) && bars <= 1024) (fail "Expected 1 to 1024 bars" <?> Key "bars")
    ident <- fields .: "id"
    title <- fields .: "title"
    tempo <- fieldWith fields "tempo" finiteNumber
    master <- fieldWith fields "masterGain" finiteNumber
    tracks <- fieldWith fields "tracks" (items "tracks" 32 (const parseTrack))
    patterns <- fieldWith fields "patterns" (items "patterns" 256 parsePattern)
    assets <- fromMaybe [] <$> optionalWith fields "assets" (items "assets" 32 (const parseAsset))
    let lengthBeats = fromIntegral (bars * meter)
        idLocations = (ident, "$.id") : rowIds "tracks" trackId tracks
          ++ rowIds "patterns" patternId patterns ++ rowIds "assets" sourceId assets
        explicitIds = Set.fromList (map fst idLocations)
        makeId base = freshId explicitIds base
        patternLengths = Map.fromList [(patternId patternValue, patternLength patternValue) | patternValue <- patterns]
        assignNoteId note = note {noteId = makeId (unId (noteId note))}
        assignPatternNotes patternValue = patternValue {patternNotes = map assignNoteId (patternNotes patternValue)}
    requireDistinctIds idLocations
    clips <- fieldWith fields "clips" (items "clips" 2048 (parseClip makeId patternLengths))
    pure $ Score emptyProject
      { projectId = ident, projectName = title, projectTempo = tempo
      , projectBeatsPerBar = meter, projectLengthBeats = lengthBeats, projectMasterGain = master
      , projectLoop = Loop False 0 lengthBeats
      , projectTracks = tracks, projectPatterns = map assignPatternNotes patterns, projectClips = clips
      } assets

scoreKeys, trackKeys, assetKeys, patternKeys, clipKeys, patchKeys, generatorKeys, transformKeys, automationKeys :: [Key]
scoreKeys = ["version","title","id","tempo","bars","beatsPerBar","masterGain","tracks","assets","patterns","clips"]
trackKeys = ["id","name","instrument","gain","pan","color","asset","patch","automation"]
assetKeys = ["id","file","name"]
patternKeys = ["id","name","length","notes","generator","transforms"]
clipKeys = ["track","pattern","at","length","transpose","gain"]
patchKeys = ["attack","release","cutoff","resonance","tone","delaySend","delayBeats","delayFeedback"]
generatorKeys = ["kind","steps","pulses","rotation","root","octaves","gate","seed","degrees","velocity"]
transformKeys = ["kind","amount"]
automationKeys = ["parameter","points"]

parseTrack :: Value -> Parser Track
parseTrack = strictObject "track" trackKeys $ \fields -> do
  track <- defaultTrack <$> fields .: "id" <*> fields .: "name" <*> fields .: "instrument"
  gain <- fieldWith fields "gain" finiteNumber
  pan <- fieldWith fields "pan" finiteNumber
  color <- fromMaybe (trackColor track) <$> optionalWith fields "color" parseColor
  asset <- fields .:? "asset"
  patch <- fromMaybe defaultPatch <$> optionalWith fields "patch" parsePatch
  lanes <- fromMaybe [] <$> optionalWith fields "automation" (items "automation lanes" 3 (const parseAutomation))
  pure track {trackGain = gain, trackPan = pan, trackColor = color, trackAssetId = asset, trackPatch = patch, trackAutomation = lanes}

parseColor :: Value -> Parser Text
parseColor = withText "color" $ \color ->
  case Text.uncons color of
    Just ('#', rgb) | Text.length rgb == 6 && Text.all isHexDigit rgb -> pure color
    _ -> fail "Expected a #RRGGBB color"

parsePatch :: Value -> Parser Patch
parsePatch = strictObject "patch" patchKeys $ \fields -> do
  let setting key fallback = fromMaybe (fallback defaultPatch) <$> optionalWith fields key finiteNumber
  Patch <$> setting "attack" patchAttack <*> setting "release" patchRelease
        <*> setting "cutoff" patchCutoff <*> setting "resonance" patchResonance
        <*> setting "tone" patchTone <*> setting "delaySend" patchDelaySend
        <*> setting "delayBeats" patchDelayBeats <*> setting "delayFeedback" patchDelayFeedback

parseAutomation :: Value -> Parser Automation
parseAutomation = strictObject "automation lane" automationKeys $ \fields ->
  Automation <$> fields .: "parameter" <*> fieldWith fields "points" (items "automation points" 4096 (const parsePoint))

parsePoint :: Value -> Parser Point
parsePoint = withArray "[absoluteBeat, value]" $ \row -> case Vector.toList row of
  [position, value] -> Point <$> (projectBeat position <?> Index 0) <*> (finiteNumber value <?> Index 1)
  _ -> fail "Expected [absoluteBeat, value]"

parseAsset :: Value -> Parser AssetSource
parseAsset = strictObject "asset" assetKeys $ \fields -> do
  ident <- fields .: "id"
  file <- fields .: "file"
  unless (isValid file && isRelative file && null (takeDrive file))
    (fail "Expected a WAV path relative to the score file" <?> Key "file")
  name <- fields .:? "name" .!= Text.pack (takeFileName file)
  pure (AssetSource ident file name)

parsePattern :: Int -> Value -> Parser Pattern
parsePattern index = strictObject "pattern" patternKeys $ \fields -> do
  ident <- fields .: "id"
  name <- fields .:? "name" .!= unId ident
  lengthBeats <- fieldWith fields "length" projectBeat
  notes <- fromMaybe [] <$> optionalWith fields "notes" (items "notes" 32768 (parseNote index))
  generator <- optionalWith fields "generator" (nativeObject "generator" generatorKeys)
  when (isJust generator && not (null notes)) (fail "Choose notes or a generator for this pattern")
  transforms <- fromMaybe [] <$> optionalWith fields "transforms"
    (items "transforms" 32 (const (nativeObject "transform" transformKeys)))
  pure (Pattern ident name lengthBeats notes generator transforms)

parseNote :: Int -> Int -> Value -> Parser Note
parseNote patternIndex noteIndex = withArray "[start, duration, pitch, velocity]" $ \row ->
  case Vector.toList row of
    [start, duration, pitch, velocity] ->
      Note (Id ("score.note." <> rowNumber patternIndex <> "." <> rowNumber noteIndex))
        <$> (projectBeat start <?> Index 0) <*> (projectBeat duration <?> Index 1)
        <*> (finiteNumber pitch <?> Index 2) <*> (finiteNumber velocity <?> Index 3)
    _ -> fail "Expected [start, duration, pitch, velocity]"

parseClip :: (Text -> Id) -> Map.Map Id Beat -> Int -> Value -> Parser Clip
parseClip makeId patternLengths index = strictObject "clip" clipKeys $ \fields -> do
  track <- fields .: "track"
  patternIdValue <- fields .: "pattern"
  position <- fieldWith fields "at" projectBeat
  patternLengthBeats <- case Map.lookup patternIdValue patternLengths of
    Nothing -> fail ("Unknown pattern " <> Text.unpack (unId patternIdValue)) <?> Key "pattern"
    Just lengthBeats -> pure lengthBeats
  lengthBeats <- fromMaybe patternLengthBeats <$> optionalWith fields "length" projectBeat
  transpose <- fromMaybe 0 <$> optionalWith fields "transpose" finiteNumber
  gain <- fromMaybe 1 <$> optionalWith fields "gain" finiteNumber
  pure (Clip (makeId ("score.clip." <> rowNumber index)) track patternIdValue position lengthBeats transpose gain)

freshId :: Set.Set Id -> Text -> Id
freshId reserved base = choose (Id base) (1 :: Int)
  where
    choose ident next
      | Set.notMember ident reserved = ident
      | otherwise = choose (Id (base <> "-" <> Text.pack (show next))) (next + 1)

rowIds :: String -> (a -> Id) -> [a] -> [(Id, String)]
rowIds field getId = zipWith locate [0 :: Int ..]
  where locate index value = (getId value, "$." <> field <> "[" <> show index <> "].id")

requireDistinctIds :: [(Id, String)] -> Parser ()
requireDistinctIds = check Map.empty
  where
    check _ [] = pure ()
    check seen ((ident, place):rest) = case Map.lookup ident seen of
      Nothing -> check (Map.insert ident place seen) rest
      Just first -> fail ("ID " <> show (Text.unpack (unId ident)) <> " is shared by " <> first <> " and " <> place)

rowNumber :: Int -> Text
rowNumber = Text.pack . show . (+ 1)

-- Project files serialize beats through Double. Validate that same precision
-- before writing, so playback and inspection use the admitted timing.
projectBeat :: Value -> Parser Beat
projectBeat value = do
  position <- parseJSON value
  parseJSON (toJSON (position :: Beat))

finiteNumber :: Value -> Parser Double
finiteNumber = withScientific "number" $ \value ->
  let number = toRealFloat value
  in if isNaN number || isInfinite number then fail "Expected a finite number" else pure number

strictObject :: String -> [Key] -> (Object -> Parser a) -> Value -> Parser a
strictObject label allowed parse = withObject label $ \fields -> do
  case filter (`notElem` allowed) (Keys.keys fields) of
    key:_ -> fail "Unknown field" <?> Key key
    [] -> parse fields

nativeObject :: FromJSON a => String -> [Key] -> Value -> Parser a
nativeObject label allowed = strictObject label allowed (parseJSON . Object)

fieldWith :: Object -> Key -> (Value -> Parser a) -> Parser a
fieldWith fields key parse = case Keys.lookup key fields of
  Nothing -> fail "Missing required field" <?> Key key
  Just value -> parse value <?> Key key

optionalWith :: Object -> Key -> (Value -> Parser a) -> Parser (Maybe a)
optionalWith fields key parse = case Keys.lookup key fields of
  Nothing -> pure Nothing
  Just value -> Just <$> parse value <?> Key key

items :: String -> Int -> (Int -> Value -> Parser a) -> Value -> Parser [a]
items label limit parse = withArray label $ \values -> do
  when (Vector.length values > limit) (fail ("Expected at most " <> show limit <> " " <> label))
  traverse (\(index,value) -> parse index value <?> Index index) (zip [0..] (Vector.toList values))

scoreSchema :: Value
scoreSchema = object
  [ "version" .= (1 :: Int)
  , "commands" .= (["build SCORE.json OUTPUT.aya","inspect PROJECT.aya","render PROJECT.aya OUTPUT.wav"] :: [Text])
  , "required" .= object
      [ "score" .= filter (/= "assets") scoreKeys
      , "track" .= take 5 trackKeys, "asset" .= take 2 assetKeys
      , "pattern" .= ["id" :: Text,"length"], "clip" .= take 3 clipKeys
      , "generator" .= generatorKeys, "transform" .= transformKeys, "automation" .= automationKeys
      ]
  , "optional" .= object
      [ "score" .= ["assets" :: Text], "track" .= drop 5 trackKeys, "asset" .= ["name" :: Text]
      , "pattern" .= filter (`notElem` ["id","length"]) patternKeys, "clip" .= drop 3 clipKeys
      ]
  , "instruments" .= map fst instrumentNames
  , "generators" .= ([minBound .. maxBound] :: [GeneratorKind])
  , "transforms" .= ([minBound .. maxBound] :: [TransformKind])
  , "automationParameters" .= ([minBound .. maxBound] :: [AutomationParameter])
  , "patchDefaults" .= defaultPatch
  , "noteTuple" .= (["startBeat","durationBeat","midiPitch","velocity"] :: [Text])
  , "pointTuple" .= (["absoluteBeat","value"] :: [Text])
  , "pitchHz" .= ("440 * 2 ** ((midiPitch - 69) / 12)" :: Text)
  , "beatsPerBar" .= (4 :: Int)
  , "example" .= example
  ]
  where
    example = object
      [ "version" .= (1 :: Int), "title" .= ("Steps" :: Text), "id" .= Id "steps"
      , "tempo" .= (120 :: Int), "bars" .= (2 :: Int), "beatsPerBar" .= (4 :: Int), "masterGain" .= (0.65 :: Double)
      , "tracks" .= [object ["id" .= Id "lead", "name" .= ("Lead" :: Text), "instrument" .= Pluck,
                            "gain" .= (0.5 :: Double), "pan" .= (0 :: Int)]]
      , "patterns" .= [object ["id" .= Id "motif", "length" .= (4 :: Int),
                              "notes" .= ([[0,0.5,60,0.8],[1,0.75,67.25,0.65]] :: [[Double]])]]
      , "clips" .= [object ["track" .= Id "lead", "pattern" .= Id "motif", "at" .= (position :: Int)]
                   | position <- [0, 4]]
      ]
