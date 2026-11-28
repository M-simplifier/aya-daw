{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Project
  ( Id(..), Beat, beat, beats, fromDecimal, Project(..), Track(..), Patch(..)
  , Instrument(..), GeneratorKind(..), TransformKind(..), AutomationParameter(..)
  , Loop(..), Tuning(..), Note(..), Pattern(..), Generator(..), Transform(..)
  , Clip(..), Asset(..), Automation(..), Point(..), DomainError(..), problem
  , emptyProject, defaultTrack, defaultPatch, instrumentNames
  , audioInstrument, audioParameter, parseSynthPatch, synthPatchJSON, synthKeys, oscillatorKeys
  ) where

import Data.Aeson
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Parser, typeMismatch)
import Data.Char (toLower)
import qualified Data.Aeson.Key as Key
import Data.Ratio ((%))
import Data.Scientific (fromFloatDigits, base10Exponent, coefficient)
import Data.Text (Text)
import qualified Data.Text as Text
import GHC.Generics (Generic)
import qualified Aya.Audio.Types as Audio

newtype Id = Id { unId :: Text }
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

-- Raw input may contain negative time. Only Aya.Compile admits it to music.
newtype Beat = Beat Rational deriving stock (Eq, Ord, Show)
  deriving newtype (Num, Fractional, Real, RealFrac)

beat :: Rational -> Beat
beat = Beat

beats :: Beat -> Double
beats (Beat value) = fromRational value

fromDecimal :: Double -> Beat
fromDecimal = Beat . toRational . fromFloatDigits

instance ToJSON Beat where toJSON = toJSON . beats
instance FromJSON Beat where
  parseJSON = withScientific "beat" $ \value ->
    if base10Exponent value < -24 || base10Exponent value > 12 || abs (coefficient value) > 10^(30 :: Int)
      then fail "Beat precision/range exceeds supported musical time"
      else pure (Beat (toRational value))

jsonFields :: Int -> Options
jsonFields prefix = defaultOptions { fieldLabelModifier = lower . drop prefix }
  where lower [] = []; lower (c:cs) = toLower c : cs

data Instrument = Bass | Pad | Bell | Lead | Pluck | Kick | Snare | Hat | Sample | Wobble | Synth
  deriving stock (Eq, Ord, Show, Enum, Bounded)
data GeneratorKind = Euclid | Arpeggio | Chords
  deriving stock (Eq, Ord, Show, Enum, Bounded)
data TransformKind = Transpose | Rotate | Reverse | Stretch | Invert | Probability
  deriving stock (Eq, Ord, Show, Enum, Bounded)
data AutomationParameter = Gain | Pan | Cutoff | WobbleRate | PmIndex | Fold | Drive | Vowel
  deriving stock (Eq, Ord, Show, Enum, Bounded)

instance ToJSON Instrument where toJSON = String . instrumentTag
instance FromJSON Instrument where parseJSON = parseTag "instrument" instrumentTag
instance ToJSON GeneratorKind where toJSON = String . generatorTag
instance FromJSON GeneratorKind where parseJSON = parseTag "generator kind" generatorTag
instance ToJSON TransformKind where toJSON = String . transformTag
instance FromJSON TransformKind where parseJSON = parseTag "transform kind" transformTag
instance ToJSON AutomationParameter where toJSON = String . automationTag
instance FromJSON AutomationParameter where parseJSON = parseTag "automation parameter" automationTag

parseTag :: (Enum a, Bounded a) => String -> (a -> Text) -> Value -> Parser a
parseTag name tag = withText name $ \value -> case lookup value [(tag choice,choice) | choice <- [minBound .. maxBound]] of
  Just choice -> pure choice
  Nothing -> fail ("Unknown " <> name <> ": " <> show value)

instrumentTag :: Instrument -> Text
instrumentTag instrument = case instrument of
  Bass -> "bass"; Pad -> "pad"; Bell -> "bell"; Lead -> "lead"; Pluck -> "pluck"
  Kick -> "kick"; Snare -> "snare"; Hat -> "hat"; Sample -> "sample"; Wobble -> "wobble"
  Synth -> "synth"

audioInstrument :: Instrument -> Audio.Instrument
audioInstrument instrument = case instrument of
  Bass -> Audio.Bass; Pad -> Audio.Pad; Bell -> Audio.Bell; Lead -> Audio.Lead; Pluck -> Audio.Pluck
  Kick -> Audio.Kick; Snare -> Audio.Snare; Hat -> Audio.Hat; Sample -> Audio.Sample
  Wobble -> Audio.Wobble; Synth -> Audio.Synth

audioParameter :: AutomationParameter -> Audio.Parameter
audioParameter parameter = case parameter of
  Gain -> Audio.Gain; Pan -> Audio.Pan; Cutoff -> Audio.Cutoff
  WobbleRate -> Audio.WobbleRate; PmIndex -> Audio.PmIndex; Fold -> Audio.Fold
  Drive -> Audio.Drive; Vowel -> Audio.Vowel
generatorTag :: GeneratorKind -> Text
generatorTag kind = case kind of Euclid -> "euclid"; Arpeggio -> "arpeggio"; Chords -> "chords"
transformTag :: TransformKind -> Text
transformTag kind = case kind of
  Transpose -> "transpose"; Rotate -> "rotate"; Reverse -> "reverse"; Stretch -> "stretch"
  Invert -> "invert"; Probability -> "probability"
automationTag :: AutomationParameter -> Text
automationTag parameter = case parameter of
  Gain -> "gain"; Pan -> "pan"; Cutoff -> "cutoff"; WobbleRate -> "wobbleRate"
  PmIndex -> "pmIndex"; Fold -> "fold"; Drive -> "drive"; Vowel -> "vowel"

data Project = Project
  { projectSchemaVersion :: Int, projectId :: Id, projectName :: Text
  , projectTempo :: Double, projectBeatsPerBar :: Int, projectLengthBeats :: Beat
  , projectMasterGain :: Double, projectLoop :: Loop, projectTuning :: Tuning
  , projectTracks :: [Track], projectPatterns :: [Pattern], projectClips :: [Clip]
  , projectAssets :: [Asset]
  } deriving stock (Eq, Show, Generic)
instance ToJSON Project where toJSON = genericToJSON (jsonFields 7)
instance FromJSON Project where parseJSON = genericParseJSON (jsonFields 7)

data Loop = Loop { loopEnabled :: Bool, loopStart :: Beat, loopEnd :: Beat }
  deriving stock (Eq, Show, Generic)
instance ToJSON Loop where toJSON = genericToJSON (jsonFields 4)
instance FromJSON Loop where parseJSON = genericParseJSON (jsonFields 4)

data Tuning = Tuning
  { tuningDivisions :: Int, tuningReferenceHz :: Double, tuningRoot :: Double
  , tuningScale :: [Int]
  } deriving stock (Eq, Show, Generic)
instance ToJSON Tuning where toJSON = genericToJSON (jsonFields 6)
instance FromJSON Tuning where parseJSON = genericParseJSON (jsonFields 6)

data Track = Track
  { trackId :: Id, trackName :: Text, trackColor :: Text, trackInstrument :: Instrument
  , trackGain :: Double, trackPan :: Double, trackMute :: Bool, trackSolo :: Bool
  , trackPatch :: Patch, trackAssetId :: Maybe Id, trackAutomation :: [Automation]
  } deriving stock (Eq, Show, Generic)
instance ToJSON Track where toJSON = genericToJSON (jsonFields 5)
instance FromJSON Track where parseJSON = genericParseJSON (jsonFields 5)

data Patch = Patch
  { patchAttack :: Double, patchRelease :: Double, patchCutoff :: Double
  , patchResonance :: Double, patchTone :: Double, patchDelaySend :: Double
  , patchDelayBeats :: Double, patchDelayFeedback :: Double, patchWobbleRate :: Double
  , patchSynth :: Audio.SynthPatch
  } deriving stock (Eq, Show)
instance ToJSON Patch where
  toJSON patch = object $
    [ "attack" .= patchAttack patch, "release" .= patchRelease patch
    , "cutoff" .= patchCutoff patch, "resonance" .= patchResonance patch, "tone" .= patchTone patch
    , "delaySend" .= patchDelaySend patch, "delayBeats" .= patchDelayBeats patch
    , "delayFeedback" .= patchDelayFeedback patch
    ] ++ ["wobbleRate" .= patchWobbleRate patch | patchWobbleRate patch /= Audio.defaultWobbleRate]
      ++ ["synth" .= synthPatchJSON (patchSynth patch) | patchSynth patch /= Audio.defaultSynthPatch]
instance FromJSON Patch where
  parseJSON = withObject "Patch" $ \fields -> Patch
    <$> fields .: "attack" <*> fields .: "release" <*> fields .: "cutoff"
    <*> fields .: "resonance" <*> fields .: "tone" <*> fields .: "delaySend"
    <*> fields .: "delayBeats" <*> fields .: "delayFeedback"
    <*> optionalSetting fields "wobbleRate" Audio.defaultWobbleRate
    <*> parseSynthField fields

parseSynthField :: Object -> Parser Audio.SynthPatch
parseSynthField fields = case KeyMap.lookup "synth" fields of
  Nothing -> pure Audio.defaultSynthPatch
  Just value -> parseSynthPatch value

synthKeys, oscillatorKeys :: [Key]
synthKeys =
  [ "oscA", "oscB", "modRatio", "pmIndex", "pmDepth", "fold", "drive", "bias", "subLevel"
  , "subRatio", "formant", "vowel", "vowelDepth", "motionSkew", "oscBPm", "ringMix"
  ]
oscillatorKeys = ["shape", "ratio", "level"]

parseSynthPatch :: Value -> Parser Audio.SynthPatch
parseSynthPatch = patchObject "synth patch" synthKeys $ \fields -> do
  let defaults = Audio.defaultSynthPatch
      setting key field = optionalSetting fields key (field defaults)
      oscillator key get = case KeyMap.lookup key fields of
        Nothing -> pure (get defaults)
        Just value -> parseOscillator (get defaults) value
  Audio.SynthPatch <$> oscillator "oscA" Audio.synthOscA <*> oscillator "oscB" Audio.synthOscB
    <*> setting "modRatio" Audio.synthModRatio <*> setting "pmIndex" Audio.synthPmIndex
    <*> setting "pmDepth" Audio.synthPmDepth <*> setting "fold" Audio.synthFold
    <*> setting "drive" Audio.synthDrive <*> setting "bias" Audio.synthBias
    <*> setting "subLevel" Audio.synthSubLevel <*> setting "subRatio" Audio.synthSubRatio
    <*> setting "formant" Audio.synthFormant <*> setting "vowel" Audio.synthVowel
    <*> setting "vowelDepth" Audio.synthVowelDepth <*> setting "motionSkew" Audio.synthMotionSkew
    <*> setting "oscBPm" Audio.synthOscBPm <*> setting "ringMix" Audio.synthRingMix

parseOscillator :: Audio.Oscillator -> Value -> Parser Audio.Oscillator
parseOscillator defaults = patchObject "oscillator" oscillatorKeys $ \fields -> do
  shape <- case KeyMap.lookup "shape" fields of
    Nothing -> pure (Audio.oscShape defaults)
    Just value -> parseTag "oscillator shape" waveformTag value
  Audio.Oscillator shape <$> optionalSetting fields "ratio" (Audio.oscRatio defaults)
    <*> optionalSetting fields "level" (Audio.oscLevel defaults)

optionalSetting :: FromJSON a => Object -> Key -> a -> Parser a
optionalSetting fields key fallback = case KeyMap.lookup key fields of
  Nothing -> pure fallback
  Just value -> parseJSON value

patchObject :: String -> [Key] -> (Object -> Parser a) -> Value -> Parser a
patchObject name keys parse value = case value of
  Object fields -> case filter (`notElem` keys) (KeyMap.keys fields) of
    [] -> parse fields
    extra -> fail ("Unknown " <> name <> " fields: " <> show (map Key.toText extra))
  _ -> typeMismatch name value

waveformTag :: Audio.Waveform -> Text
waveformTag = Text.toLower . Text.pack . show

synthPatchJSON :: Audio.SynthPatch -> Value
synthPatchJSON patch = object $
  ["oscA" .= oscillatorJSON (Audio.synthOscA patch), "oscB" .= oscillatorJSON (Audio.synthOscB patch)]
  ++ [Key.fromText key .= value | (key, _, value) <- Audio.synthPatchRanges patch, '.' `notElem` Text.unpack key]
  where
    oscillatorJSON osc = object
      ["shape" .= waveformTag (Audio.oscShape osc), "ratio" .= Audio.oscRatio osc, "level" .= Audio.oscLevel osc]

data Pattern = Pattern
  { patternId :: Id, patternName :: Text, patternLength :: Beat
  , patternNotes :: [Note], patternGenerator :: Maybe Generator
  , patternTransforms :: [Transform]
  } deriving stock (Eq, Show, Generic)
instance ToJSON Pattern where toJSON = genericToJSON (jsonFields 7)
instance FromJSON Pattern where parseJSON = genericParseJSON (jsonFields 7)

data Note = Note
  { noteId :: Id, noteStart :: Beat, noteDuration :: Beat
  , notePitch :: Double, noteVelocity :: Double
  } deriving stock (Eq, Show, Generic)
instance ToJSON Note where toJSON = genericToJSON (jsonFields 4)
instance FromJSON Note where parseJSON = genericParseJSON (jsonFields 4)

data Generator = Generator
  { generatorKind :: GeneratorKind, generatorSteps :: Int, generatorPulses :: Int
  , generatorRotation :: Int, generatorRoot :: Double, generatorOctaves :: Int
  , generatorGate :: Double, generatorSeed :: Int, generatorDegrees :: [Int]
  , generatorVelocity :: Double
  } deriving stock (Eq, Show, Generic)
instance ToJSON Generator where toJSON = genericToJSON (jsonFields 9)
instance FromJSON Generator where parseJSON = genericParseJSON (jsonFields 9)

data Transform = Transform { transformKind :: TransformKind, transformAmount :: Double }
  deriving stock (Eq, Show, Generic)
instance ToJSON Transform where toJSON = genericToJSON (jsonFields 9)
instance FromJSON Transform where parseJSON = genericParseJSON (jsonFields 9)

data Clip = Clip
  { clipId :: Id, clipTrackId :: Id, clipPatternId :: Id
  , clipStart :: Beat, clipLength :: Beat, clipTranspose :: Double, clipGain :: Double
  } deriving stock (Eq, Show, Generic)
instance ToJSON Clip where toJSON = genericToJSON (jsonFields 4)
instance FromJSON Clip where parseJSON = genericParseJSON (jsonFields 4)

data Asset = Asset
  { assetId :: Id, assetName :: Text, assetData :: Text
  , assetSampleRate :: Int, assetChannels :: Int, assetFrames :: Int
  } deriving stock (Eq, Show, Generic)
instance ToJSON Asset where toJSON = genericToJSON (jsonFields 5)
instance FromJSON Asset where
  parseJSON = withObject "WAV asset" $ \o -> Asset <$> o .: "id" <*> o .: "name" <*> o .: "data"
    <*> o .:? "sampleRate" .!= 0 <*> o .:? "channels" .!= 0 <*> o .:? "frames" .!= 0

data Automation = Automation { automationParameter :: AutomationParameter, automationPoints :: [Point] }
  deriving stock (Eq, Show, Generic)
instance ToJSON Automation where toJSON = genericToJSON (jsonFields 10)
instance FromJSON Automation where parseJSON = genericParseJSON (jsonFields 10)

data Point = Point { pointBeat :: Beat, pointValue :: Double }
  deriving stock (Eq, Show, Generic)
instance ToJSON Point where toJSON = genericToJSON (jsonFields 5)
instance FromJSON Point where parseJSON = genericParseJSON (jsonFields 5)

data DomainError = DomainError { errorPath :: Text, errorCode :: Text, errorMessage :: Text }
  deriving stock (Eq, Show, Generic)
instance ToJSON DomainError where toJSON = genericToJSON (jsonFields 5)

problem :: Text -> Text -> Text -> [DomainError]
problem path code message = [DomainError path code message]

defaultPatch :: Patch
defaultPatch = Patch 0.01 0.35 7000 0.12 0.5 0.15 0.75 0.32 Audio.defaultWobbleRate Audio.defaultSynthPatch

defaultTrack :: Id -> Text -> Instrument -> Track
defaultTrack ident name instrument = Track ident name "#77b8ac" instrument 0.55 0 False False defaultPatch Nothing []

instrumentNames :: [(Instrument, Text)]
instrumentNames = [(Bass,"ベース"),(Pad,"パッド"),(Bell,"ベル"),(Lead,"リード"),
  (Pluck,"プラック"),(Kick,"キック"),(Snare,"スネア"),(Hat,"ハット"),(Sample,"サンプル"),
  (Wobble,"グロウル"),(Synth,"シンセ")]

emptyProject :: Project
emptyProject = Project 1 (Id "aya-project") "無題の曲" 108 4 (beat (32 % 1)) 0.75
  (Loop False 0 16) (Tuning 12 440 60 [0,2,3,5,7,8,10])
  [defaultTrack (Id "track-1") "トラック 1" Pad] [] [] []
