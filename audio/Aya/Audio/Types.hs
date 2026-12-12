{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Audio.Types
  ( Frame, sampleRate, Instrument(..), Parameter(..), AudioPatch(..), defaultPatch
  , defaultWobbleRate, wobbleRateMin, wobbleRateMax
  , Waveform(..), Oscillator(..), SynthPatch(..), defaultSynthPatch
  , synthPatchRanges, parameterRange, supportsParameter
  , AudioTrack(..), AudioNote(..), Automation(..), PCM(..), AudioSample(..)
  , AudioPlan(.., AudioPlan), AudioError(..), TransportCommand(..), EngineStatus(..)
  , RenderReport(..), instrumentName, instrumentFromName
  ) where

import Aya.Audio.Mix (Mixer, defaultMixer)
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector.Storable as Vector

type Frame = Int64

sampleRate :: Int
sampleRate = 48000

-- Existing ordinals are part of the flat audio plan. Append new instruments.
data Instrument = Bass | Pad | Bell | Lead | Pluck | Kick | Snare | Hat | Sample | Wobble | Synth
                | Choir | Bowed | Glass | Piano | Fracture
  deriving stock (Eq, Ord, Show, Read, Enum, Bounded)

-- Existing parameter ordinals are part of the flat audio plan.
data Parameter = Gain | Pan | Cutoff | WobbleRate | PmIndex | Fold | Drive | Vowel | Expression | Pedal | Bend
  deriving stock (Eq, Ord, Show, Read, Enum, Bounded)

data AudioPatch = AudioPatch
  { patchAttack :: !Double
  , patchRelease :: !Double
  , patchCutoff :: !Double
  , patchResonance :: !Double
  , patchTone :: !Double
  , patchDelaySend :: !Double
  , patchDelayBeats :: !Double
  , patchDelayFeedback :: !Double
  , patchWobbleRate :: !Double -- Cycles per quarter note.
  , patchSynth :: !SynthPatch
  } deriving stock (Eq, Show)

defaultPatch :: AudioPatch
defaultPatch = AudioPatch 0.012 0.28 9000 0.12 0.5 0.12 0.75 0.32 defaultWobbleRate defaultSynthPatch

defaultWobbleRate, wobbleRateMin, wobbleRateMax :: Double
defaultWobbleRate = 2
wobbleRateMin = 0.5
wobbleRateMax = 4

data Waveform = Sine | Triangle | Saw | Pulse
  deriving stock (Eq, Ord, Show, Read, Enum, Bounded)

data Oscillator = Oscillator
  { oscShape :: !Waveform
  , oscRatio :: !Double
  , oscLevel :: !Double
  } deriving stock (Eq, Show)

data SynthPatch = SynthPatch
  { synthOscA :: !Oscillator
  , synthOscB :: !Oscillator
  , synthModRatio :: !Double
  , synthPmIndex :: !Double -- Radians on oscillator A.
  , synthPmDepth :: !Double -- Additional radians at the peak of the beat envelope.
  , synthFold :: !Double
  , synthDrive :: !Double
  , synthBias :: !Double
  , synthSubLevel :: !Double
  , synthSubRatio :: !Double
  , synthFormant :: !Double
  , synthVowel :: !Double
  , synthVowelDepth :: !Double
  , synthMotionSkew :: !Double -- Which fraction of the cycle contains its rise.
  , synthOscBPm :: !Double -- Relative depth and polarity on oscillator B.
  , synthRingMix :: !Double -- Crossfade between sum and multiplication.
  } deriving stock (Eq, Show)

defaultSynthPatch :: SynthPatch
defaultSynthPatch = SynthPatch (Oscillator Saw 1 0.68) (Oscillator Triangle 2 0.32)
  2 0.55 0.65 0.25 1.1 0 0.22 1 0.34 0.37 0.31 0.42 (-0.37) 0

synthPatchRanges :: SynthPatch -> [(Text, (Double,Double), Double)]
synthPatchRanges patch =
  oscillator "oscA." (synthOscA patch) ++ oscillator "oscB." (synthOscB patch) ++
  [ ("modRatio",(0.25,16),synthModRatio patch)
  , ("pmIndex",parameterRange PmIndex,synthPmIndex patch)
  , ("pmDepth",(0,8),synthPmDepth patch)
  , ("fold",parameterRange Fold,synthFold patch)
  , ("drive",parameterRange Drive,synthDrive patch)
  , ("bias",(-1,1),synthBias patch)
  , ("subLevel",(0,1),synthSubLevel patch)
  , ("subRatio",(0.25,2),synthSubRatio patch)
  , ("formant",(0,1),synthFormant patch)
  , ("vowel",parameterRange Vowel,synthVowel patch)
  , ("vowelDepth",(-1,1),synthVowelDepth patch)
  , ("motionSkew",(0.1,0.9),synthMotionSkew patch)
  , ("oscBPm",(-2,2),synthOscBPm patch)
  , ("ringMix",(0,1),synthRingMix patch)
  ]
  where
    oscillator prefix osc =
      [(prefix <> "ratio", (0.25,16), oscRatio osc), (prefix <> "level", (0,1), oscLevel osc)]

parameterRange :: Parameter -> (Double,Double)
parameterRange parameter = case parameter of
  Gain -> (0,4)
  Pan -> (-1,1)
  Cutoff -> (20,20000)
  WobbleRate -> (wobbleRateMin,wobbleRateMax)
  PmIndex -> (0,8)
  Fold -> (0,8)
  Drive -> (0,12)
  Vowel -> (0,1)
  Expression -> (0,1)
  Pedal -> (0,1)
  Bend -> (-12,12)

supportsParameter :: Instrument -> Parameter -> Bool
supportsParameter instrument parameter = case parameter of
  Gain -> True
  Pan -> True
  Cutoff -> True
  WobbleRate -> instrument == Wobble || hasSynth
  PmIndex -> hasSynth
  Fold -> hasSynth
  Drive -> hasSynth
  Vowel -> hasSynth || instrument == Choir
  Expression -> instrument `elem` [Choir, Bowed, Glass]
  Pedal -> instrument == Piano
  Bend -> instrument `elem`
    [Bass, Pad, Bell, Lead, Pluck, Wobble, Synth, Choir, Bowed, Glass, Piano, Fracture]
  where
    hasSynth = instrument == Synth || instrument == Fracture

data Automation = Automation
  { automationParameter :: !Parameter
  , automationPoints :: ![(Frame, Double)]
  } deriving stock (Eq, Show)

data AudioTrack = AudioTrack
  { trackId :: !Text
  , trackInstrument :: !Instrument
  , trackGain :: !Double
  , trackPan :: !Double
  , trackMuted :: !Bool
  , trackPatch :: !AudioPatch
  , trackSampleId :: !(Maybe Text)
  , trackAutomation :: ![Automation]
  } deriving stock (Eq, Show)

data AudioNote = AudioNote
  { noteId :: !Text
  , noteTrackId :: !Text
  , noteStartFrame :: !Frame
  , noteDurationFrames :: !Frame
  , noteFrequency :: !Double
  , noteVelocity :: !Double
  } deriving stock (Eq, Show)

-- PCM samples are finite, interleaved and normalized. Only mono/stereo is admitted.
data PCM = PCM
  { pcmSampleRate :: !Int
  , pcmChannels :: !Int
  , pcmFrames :: !Int
  , pcmSamples :: !(Vector.Vector Float)
  } deriving stock (Eq, Show)

data AudioSample = AudioSample
  { sampleId :: !Text
  , samplePCM :: !PCM
  } deriving stock (Eq, Show)

data AudioPlan = SessionPlan
  { planTempo :: !Double
  , planLengthFrames :: !Frame
  , planMasterGain :: !Double
  , planLoop :: !(Maybe (Frame, Frame))
  , planTracks :: ![AudioTrack]
  , planNotes :: ![AudioNote]
  , planSamples :: ![AudioSample]
  , planMixer :: !Mixer
  , planSilenceFrame :: !(Maybe Frame)
  , planTempoEvents :: ![(Frame, Double)]
  } deriving stock (Eq, Show)

-- | The original straight-through session. A plan built with this constructor
-- has one tempo and no additional processing or final cue.
pattern AudioPlan :: Double -> Frame -> Double -> Maybe (Frame, Frame)
                  -> [AudioTrack] -> [AudioNote] -> [AudioSample] -> AudioPlan
pattern AudioPlan tempo len gain loop tracks notes samples <-
  SessionPlan tempo len gain loop tracks notes samples _ _ _ where
  AudioPlan tempo len gain loop tracks notes samples =
    SessionPlan tempo len gain loop tracks notes samples defaultMixer Nothing []
{-# COMPLETE AudioPlan #-}

newtype AudioError = AudioError { audioErrorMessage :: Text }
  deriving stock (Eq, Show)

data TransportCommand = Play | Pause | Stop | Seek !Frame
  deriving stock (Eq, Show)

data EngineStatus = EngineStatus
  { engineAvailable :: !Bool
  , enginePlaying :: !Bool
  , engineFrame :: !Frame
  , engineSampleRate :: !Int
  , engineBufferFrames :: !Int
  , enginePeakL :: !Double
  , enginePeakR :: !Double
  , engineUnderruns :: !Int64
  , engineLateBuffers :: !Int64
  , engineProcessedBuffers :: !Int64
  , engineMaxProcessMicros :: !Double
  , engineVoiceOverflows :: !Int64
  , engineClippedSamples :: !Int64
  , engineMessage :: !Text
  , engineTrackPeaks :: ![(Double, Double)]
  , engineBusPeaks :: ![(Double, Double)]
  } deriving stock (Eq, Show)

data RenderReport = RenderReport
  { renderPath :: !FilePath
  , renderFrames :: !Frame
  , renderDuration :: !Double
  , renderPeak :: !Double
  , renderClippedSamples :: !Int64
  } deriving stock (Eq, Show)

instrumentName :: Instrument -> Text
instrumentName = Text.toLower . Text.pack . show

instrumentFromName :: Text -> Maybe Instrument
instrumentFromName name = lookup (Text.toLower name) [(instrumentName i, i) | i <- [minBound .. maxBound]]
