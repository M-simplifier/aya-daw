{-# LANGUAGE OverloadedStrings #-}
module Score (Score(..), AssetSource(..), ProjectFile(..), ContourInput, solveContour, scoreSchema) where

import Aya.Project
import Aya.Conductor (emptyConductor)
import Aya.Mix (defaultMixer, parseMixer)
import Control.Monad (unless, when)
import Data.Aeson
import qualified Data.Aeson.KeyMap as Keys
import Data.Aeson.Types (JSONPathElement(..), Parser)
import Data.Char (isHexDigit)
import Data.List.NonEmpty (NonEmpty(..))
import qualified Data.List.NonEmpty as NonEmpty
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Ratio ((%))
import Data.Scientific (fromFloatDigits, toRealFloat)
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

data Motif = Motif
  { motifUnit :: Beat
  , motifCells :: [MotifCell]
  , motifGate :: Rational
  , motifPairMidpoint :: Rational
  }

data MotifCell = MotifCell !Integer !CellSound
data CellSound = Rest | Attack !Double !Double

newtype ContourInput = ContourInput (NonEmpty (NonEmpty Stress))

data Stress = Stress !Rational !(NonEmpty Rational)

data Ending = Ending !Rational !(NonEmpty ContourPath)

data ContourPath = ContourPath
  { pathCost :: !Rational
  , pathLastInterval :: !Rational
  , pathReversedPitches :: !(NonEmpty Rational)
  }

instance FromJSON ContourInput where
  parseJSON = strictObject "contour request" ["phrases"] $ \fields ->
    ContourInput <$> fieldWith fields "phrases"
      (nonEmptyItems "phrases" 16 (nonEmptyItems "stresses" 64 parseStress))

parseStress :: Value -> Parser Stress
parseStress = strictObject "stress" stressKeys $ \fields -> do
  suggested <- fieldWith fields "suggested" pitch
  allowed <- fieldWith fields "allowed" (nonEmptyItems "allowed pitches" 16 pitch)
  pure (Stress suggested (NonEmpty.sort (NonEmpty.nub allowed)))
  where pitch value = toRational . fromFloatDigits <$> numberInRange 0 127 value

nonEmptyItems :: String -> Int -> (Value -> Parser a) -> Value -> Parser (NonEmpty a)
nonEmptyItems label limit parse value = do
  values <- items label limit (const parse) value
  maybe (fail ("Expected at least one entry in " <> label)) pure (NonEmpty.nonEmpty values)

solveContour :: ContourInput -> NonEmpty (NonEmpty Double)
solveContour (ContourInput phrases) = solvePhrase <$> phrases

-- Future costs depend on the last pitch and interval. Keep the cheapest prefix
-- for each of those pairs. Endings sort by pitch, and paths by last interval.
solvePhrase :: NonEmpty Stress -> NonEmpty Double
solvePhrase (Stress firstAim firstChoices :| remaining) =
  fromRational <$> NonEmpty.reverse (pathReversedPitches winner)
  where
    initial = (firstAim, start <$> firstChoices)
    start pitch = Ending pitch (ContourPath (2 * abs (pitch - firstAim)) 0 (pitch :| []) :| [])
    (_, endings) = foldl' advance initial remaining
    winner = cheapest (endings >>= \(Ending _ paths) -> paths)

    advance (priorAim, priorEndings) (Stress aim choices) = (aim, newEnding <$> choices)
      where
        desiredInterval = aim - priorAim
        newEnding pitch = Ending pitch (bestPrefix pitch <$> NonEmpty.reverse priorEndings)
        bestPrefix pitch (Ending priorPitch paths) = cheapest (extend <$> NonEmpty.reverse paths)
          where
            interval = pitch - priorPitch
            pitchCost = 3 * abs (pitch - aim)
            -- Match the original bridge's ties by preferring the larger prior interval here.
            extend path = ContourPath
              (pathCost path + pitchCost + motionCost (pathLastInterval path) interval desiredInterval)
              interval (NonEmpty.cons pitch (pathReversedPitches path))

cheapest :: NonEmpty ContourPath -> ContourPath
cheapest (first :| rest) = foldl' choose first rest
  where choose best candidate
          | pathCost candidate < pathCost best = candidate
          | otherwise = best

motionCost :: Rational -> Rational -> Rational -> Rational
motionCost previous interval desired =
  2 * abs (interval - desired) + (max 0 (abs interval - 7)) ^ (2 :: Int) + recovery
  where
    recovery
      | abs previous >= 5 && interval /= 0 && (signum previous == signum interval || abs interval > 3) = 11
      | otherwise = 0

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
    unless (meter >= (1 :: Int) && meter <= 16) (fail "Expected 1 to 16 beats per bar" <?> Key "beatsPerBar")
    bars <- fields .: "bars"
    unless (bars >= (1 :: Int) && bars <= 1024) (fail "Expected 1 to 1024 bars" <?> Key "bars")
    ident <- fields .: "id"
    title <- fields .: "title"
    tempo <- fieldWith fields "tempo" finiteNumber
    master <- fieldWith fields "masterGain" finiteNumber
    tracks <- fieldWith fields "tracks" (items "tracks" 64 (const parseTrack))
    conductor <- fields .:! "conductor" .!= emptyConductor
    mixer <- fromMaybe defaultMixer <$> optionalWith fields "mixer" parseMixer
    silence <- fields .:! "silenceFrame"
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
      , projectConductor = conductor, projectMixer = mixer, projectSilenceFrame = silence
      , projectTracks = tracks, projectPatterns = map assignPatternNotes patterns, projectClips = clips
      } assets

scoreKeys, trackKeys, assetKeys, patternKeys, clipKeys, patchKeys, generatorKeys, transformKeys, automationKeys :: [Key]
scoreKeys = ["version","title","id","tempo","bars","beatsPerBar","masterGain","tracks","patterns","clips"] ++ optionalScoreKeys
optionalScoreKeys :: [Key]
optionalScoreKeys = ["assets","conductor","mixer","silenceFrame"]
trackKeys = ["id","name","instrument","gain","pan","color","asset","patch","automation"]
assetKeys = ["id","file","name"]
patternKeys = ["id","name","length","notes","generator","motif","transforms"]
clipKeys = ["track","pattern","at","length","transpose","gain"]
patchKeys = ["attack","release","cutoff","resonance","tone","delaySend","delayBeats","delayFeedback","wobbleRate","synth"]
generatorKeys = ["kind","steps","pulses","rotation","root","octaves","gate","seed","degrees","velocity"]
transformKeys = ["kind","amount"]
automationKeys = ["parameter","points"]

motifRequired, motifOptional :: [Key]
motifRequired = ["unit","cells","pitches"]
motifOptional = ["velocities","gate","swing","rotateCells"]

stressKeys :: [Key]
stressKeys = ["suggested", "allowed"]

parseTrack :: Value -> Parser Track
parseTrack = strictObject "track" trackKeys $ \fields -> do
  track <- defaultTrack <$> fields .: "id" <*> fields .: "name" <*> fields .: "instrument"
  gain <- fieldWith fields "gain" finiteNumber
  pan <- fieldWith fields "pan" finiteNumber
  color <- fromMaybe (trackColor track) <$> optionalWith fields "color" parseColor
  asset <- fields .:? "asset"
  patch <- fromMaybe defaultPatch <$> optionalWith fields "patch" parsePatch
  lanes <- fromMaybe [] <$> optionalWith fields "automation" (items "automation lanes" laneCount (const parseAutomation))
  pure track {trackGain = gain, trackPan = pan, trackColor = color, trackAssetId = asset, trackPatch = patch, trackAutomation = lanes}
  where laneCount = length ([minBound .. maxBound] :: [AutomationParameter])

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
        <*> setting "wobbleRate" patchWobbleRate
        <*> (fromMaybe (patchSynth defaultPatch) <$> optionalWith fields "synth" parseSynthPatch)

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
  exactLength <- fields .: "length"
  lengthBeats <- serializedBeat exactLength <?> Key "length"
  when (Keys.member "motif" fields && any (`Keys.member` fields) ["notes", "generator"])
    (fail "Choose one of notes, generator, or motif for this pattern" <?> Key "motif")
  notes <- fromMaybe [] <$> optionalWith fields "notes" (items "notes" 32768 (parseNote index))
  generator <- optionalWith fields "generator" (nativeObject "generator" generatorKeys)
  when (isJust generator && not (null notes)) (fail "Choose notes or a generator for this pattern")
  motif <- optionalWith fields "motif" (parseMotif exactLength)
  transforms <- fromMaybe [] <$> optionalWith fields "transforms"
    (items "transforms" 32 (const (nativeObject "transform" transformKeys)))
  pure (Pattern ident name lengthBeats (maybe notes (motifNotes index) motif) generator transforms)

parseMotif :: Beat -> Value -> Parser Motif
parseMotif lengthBeats = strictObject "motif" (motifRequired ++ motifOptional) $ \fields -> do
  unit <- beat <$> fieldWith fields "unit" positiveRatio
  pulses <- fieldWith fields "cells" (items "cells" 32768 (const positiveInteger))
  let cellCount = length pulses
      totalPulses = foldl' (\total count -> total + toInteger count) 0 pulses
  when (cellCount == 0) (fail "A motif needs at least one cell" <?> Key "cells")
  when (fromInteger totalPulses * unit > lengthBeats)
    (fail "Motif cells extend past the pattern length" <?> Key "cells")
  pitches <- fieldWith fields "pitches" (cellValues "pitch or null" cellCount parsePitch)
  velocities <- fromMaybe (replicate cellCount 0.8) <$> optionalWith fields "velocities"
    (cellValues "velocity" cellCount (numberInRange 0 1))
  gate <- fromMaybe 1 <$> optionalWith fields "gate" positiveRatio
  when (gate > 1) (fail "Gate must be greater than 0 and at most 1" <?> Key "gate")
  midpoint <- fromMaybe 1 <$> optionalWith fields "swing" parsePairMidpoint
  rotation <- fromMaybe 0 <$> optionalWith fields "rotateCells" parseJSON
  let splitIndex = (cellCount - rotation `mod` cellCount) `mod` cellCount
      (before, after) = splitAt splitIndex pulses
      cells = zipWith3 makeCell (after ++ before) pitches velocities
  pure (Motif unit cells gate midpoint)
  where
    cellValues label count parse = withArray label $ \values -> do
      unless (Vector.length values == count) (fail ("Expected one " <> label <> " per cell"))
      Vector.toList <$> Vector.imapM (\index value -> parse value <?> Index index) values
    parsePitch Null = pure Nothing
    parsePitch value = Just <$> numberInRange 0 127 value
    makeCell pulses pitch velocity = MotifCell (toInteger pulses) (maybe Rest (`Attack` velocity) pitch)

numberInRange :: Double -> Double -> Value -> Parser Double
numberInRange lo hi value = do
  number <- finiteNumber value
  unless (number >= lo && number <= hi)
    (fail ("Expected a number between " <> show lo <> " and " <> show hi))
  pure number

positiveInteger :: Value -> Parser Int
positiveInteger value = do
  integer <- parseJSON value
  unless (integer > 0) (fail "Expected a positive integer")
  pure integer

positivePair :: Value -> Parser (Integer, Integer)
positivePair = withArray "a pair of positive integers" $ \pair -> case Vector.toList pair of
  [first, second] -> (,) <$> (part first <?> Index 0) <*> (part second <?> Index 1)
  _ -> fail "Expected a pair of positive integers"
  where part = fmap toInteger . positiveInteger

positiveRatio :: Value -> Parser Rational
positiveRatio value@(Number _) = do
  position <- parseJSON value :: Parser Beat
  unless (position > 0) (fail "Expected a positive number or [numerator, denominator]")
  pure (toRational position)
positiveRatio value = uncurry (%) <$> positivePair value

parsePairMidpoint :: Value -> Parser Rational
parsePairMidpoint value = do
  (first, second) <- positivePair value
  pure (2 * first % (first + second))

motifNotes :: Int -> Motif -> [Note]
motifNotes patternIndex motif = go 0 0 (motifCells motif)
  where
    totalPulses = foldl' (\total (MotifCell count _) -> total + count) 0 (motifCells motif)
    pulseTime pulse = motifUnit motif * beat position
      where position
              | odd pulse && pulse < totalPulses = fromInteger (pulse - 1) + motifPairMidpoint motif
              | otherwise = fromInteger pulse
    go _ _ [] = []
    go index pulse (MotifCell count sound : rest) = case sound of
      Rest -> following
      Attack pitch velocity -> Note (scoreNoteId patternIndex index) start (end - start) pitch velocity : following
      where
        nextPulse = pulse + count
        following = go (index + 1) nextPulse rest
        exactStart = pulseTime pulse
        exactEnd = exactStart + beat (motifGate motif) * (pulseTime nextPulse - exactStart)
        start = motifProjectBeat exactStart
        end = motifProjectBeat exactEnd

-- Use one decimal grid for both interval ends. Independently rounding the
-- start and duration through Double can make an exact fit exceed its cell.
-- At Aya's maximum pattern length, these decimals survive a project round trip.
motifProjectBeat :: Beat -> Beat
motifProjectBeat position = beat (floor (toRational position * fromInteger resolution) % resolution)
  where resolution = 1000000000000

parseNote :: Int -> Int -> Value -> Parser Note
parseNote patternIndex noteIndex = withArray "[start, duration, pitch, velocity]" $ \row ->
  case Vector.toList row of
    [start, duration, pitch, velocity] ->
      Note (scoreNoteId patternIndex noteIndex)
        <$> (projectBeat start <?> Index 0) <*> (projectBeat duration <?> Index 1)
        <*> (finiteNumber pitch <?> Index 2) <*> (finiteNumber velocity <?> Index 3)
    _ -> fail "Expected [start, duration, pitch, velocity]"

scoreNoteId :: Int -> Int -> Id
scoreNoteId patternIndex noteIndex = Id ("score.note." <> rowNumber patternIndex <> "." <> rowNumber noteIndex)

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
projectBeat value = parseJSON value >>= serializedBeat

serializedBeat :: Beat -> Parser Beat
serializedBeat = parseJSON . toJSON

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
  , "commands" .= (["build SCORE.json OUTPUT.aya","inspect PROJECT.aya","render PROJECT.aya OUTPUT.wav",
                    "contour INPUT.json","capabilities","schema edit","schema export","schema perform","schema master",
                    "schema conductor","schema mixer"] :: [Text])
  , "conductorExample" .= object
      [ "anchors" .= [object ["beat" .= (2 :: Int), "seconds" .= (1.2 :: Double)]]
      , "markers" .= [object ["name" .= ("Up" :: Text), "beat" .= (2 :: Int)]] ]
  , "mixerExample" .= object
      ["master" .= [object ["type" .= ("limiter" :: Text),"ceilingDb" .= (-1 :: Int)]]]
  , "limits" .= object ["tracks" .= (64 :: Int), "beatsPerBar" .= ([1,16] :: [Int])
      , "patterns" .= (256 :: Int), "maxPatternNotes" .= (32768 :: Int)
      , "maxResolvedNotes" .= (131072 :: Int), "beats" .= (4096 :: Int)]
  , "required" .= object
      [ "score" .= filter (`notElem` optionalScoreKeys) scoreKeys
      , "track" .= take 5 trackKeys, "asset" .= take 2 assetKeys
      , "pattern" .= ["id" :: Text,"length"], "clip" .= take 3 clipKeys
      , "generator" .= generatorKeys, "transform" .= transformKeys, "automation" .= automationKeys
      , "motif" .= motifRequired
      , "contour" .= ["phrases" :: Text], "stress" .= stressKeys
      ]
  , "optional" .= object
      [ "score" .= optionalScoreKeys, "track" .= drop 5 trackKeys, "asset" .= ["name" :: Text]
      , "pattern" .= filter (`notElem` ["id","length"]) patternKeys, "clip" .= drop 3 clipKeys
      , "patch" .= patchKeys, "synth" .= synthKeys, "oscillator" .= oscillatorKeys, "motif" .= motifOptional
      ]
  , "instruments" .= map fst instrumentNames
  , "generators" .= ([minBound .. maxBound] :: [GeneratorKind])
  , "transforms" .= ([minBound .. maxBound] :: [TransformKind])
  , "automationParameters" .= ([minBound .. maxBound] :: [AutomationParameter])
  , "patchDefaults" .= patchDefaults
  , "synthDefaults" .= synthPatchJSON (patchSynth defaultPatch)
  , "oscillatorShapes" .= (["sine","triangle","saw","pulse"] :: [Text])
  , "motifExample" .= object
      [ "id" .= Id "hook", "length" .= (4 :: Int)
      , "motif" .= object
          [ "unit" .= ([1, 2] :: [Int]), "cells" .= ([3, 3, 1, 1] :: [Int])
          , "pitches" .= ([74, 77.25, 72, 69] :: [Double])
          , "velocities" .= ([0.94, 0.78, 0.87, 0.7] :: [Double])
          , "gate" .= ([3, 4] :: [Int]), "swing" .= ([2, 1] :: [Int])
          ]
      ]
  , "contourExample" .= object
      ["phrases" .= [[stress 60 [60], stress 65 [64, 65], stress 68 [68], stress 67 [67]]]]
  , "noteTuple" .= (["startBeat","durationBeat","midiPitch","velocity"] :: [Text])
  , "pointTuple" .= (["absoluteBeat","value"] :: [Text])
  , "pitchHz" .= ("440 * 2 ** ((midiPitch - 69) / 12)" :: Text)
  , "beatsPerBar" .= (4 :: Int)
  , "example" .= example
  ]
  where
    stress :: Double -> [Double] -> Value
    stress suggested allowed = object ["suggested" .= suggested, "allowed" .= allowed]
    patchDefaults = case toJSON defaultPatch of
      Object defaults -> Object (Keys.insert "wobbleRate" (toJSON (patchWobbleRate defaultPatch)) defaults)
      value -> value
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
