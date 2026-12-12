-- | Editable mixer model and the opaque, validated graph shared between
-- realtime and offline rendering. See docs/mixer.md for signal flow.
module Aya.Audio.Mix
  ( Mixer(..), defaultMixer, Strip(..), defaultStrip, Send(..), Insert(..)
  , Processor(..), Detector(..), Compression(..), Dip(..), Room(..), Echo(..)
  , MixPlan, compileMixer, compileMixerDetailed, MixError(..), MixFault(..)
  , describeMixError, mixerTailFrames, busIds, busIndex
  , maxMixTracks, maxMixBuses, maxInserts, maxSpatial, maxSends
  ) where

import Aya.Audio.Mix.Graph
