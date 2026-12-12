{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Offline capture of simultaneous outputs from a single kernel timeline.
module Aya.Audio.Stream (RenderTarget(..), renderLength, streamAudio) where

import Aya.Audio.Kernel
import Aya.Audio.Mix (busIndex)
import Aya.Audio.Plan
import Aya.Audio.Types
import Control.Exception (bracket)
import Control.Monad (forM, unless, when)
import Data.List (findIndex)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Vector.Storable as Vector
import qualified Data.Vector.Storable.Mutable as Mutable
import Foreign (Ptr, callocArray, mallocBytes, free, pokeElemOff)

data RenderTarget
  = Master           -- ^ Final device signal, limited to [-1,1].
  | RawMaster        -- ^ After the master fader and cue, before hard clipping.
  | TrackStem !Text  -- ^ After track inserts and fader, before bus routing.
  | BusStem !Text    -- ^ After bus inserts and fader, before downstream buses.
  deriving (Eq, Ord, Show)

-- | Number of frames in a linear bounce of an admitted plan, including tails.
renderLength :: AudioPlan -> Frame
renderLength source = planLengthFrames source + planTailFrames source

type Selection = (RenderTarget, Maybe Int)

select :: PreparedPlan -> [RenderTarget] -> Either AudioError [Selection]
select prepared targets = do
  when (null targets) (Left (AudioError "Choose at least one render target"))
  unless (Set.size (Set.fromList targets) == length targets)
    (Left (AudioError "Duplicate render target"))
  forM targets $ \target -> (target,) <$> case target of
    Master -> Right Nothing
    RawMaster -> Right (Just rawMasterTap)
    TrackStem name -> case findIndex ((== name) . trackId) (planTracks (preparedSource prepared)) of
      Nothing -> Left (AudioError ("Unknown track stem: " <> name))
      Just i -> Right (Just (trackTap i))
    BusStem name -> case busIndex (preparedMixer prepared) name of
      Nothing -> Left (AudioError ("Unknown bus stem: " <> name))
      Just i -> Right (Just (busTap i))

-- | Emit a half-open frame interval of a full, non-looping render. A prefix
-- is processed from frame zero even for late excerpts. All filters, sends,
-- cue fades and sidechains therefore see the same history as the full song.
-- Each callback owns its immutable, interleaved stereo buffers in request
-- order. The frame argument is absolute, and each block has at most 4096
-- frames. The sink may retain a block. Sink exceptions propagate after cleanup.
streamAudio :: AudioPlan -> Frame -> Frame -> [RenderTarget]
            -> (Frame -> [(RenderTarget, Vector.Vector Float)] -> IO ())
            -> IO (Either AudioError ())
streamAudio original start end targets consume =
  case admit of
    Left failure -> pure (Left failure)
    Right (prepared,selection) -> withRuntime $ \runtime ->
      bracket (mallocBytes (preparedBytes prepared)) free $ \plan ->
      bracket (callocArray tapCount) free $ \table -> do
        writePlan plan prepared
        installPlan runtime plan
        applyCommand runtime plan 1 0 0 0 0 0
        discard <- Mutable.new (blockSize*2)
        let advance !at
              | at >= start = pure ()
              | otherwise = do
                  let count = amount at start
                  Mutable.unsafeWith discard $ \buffer -> processBlock runtime plan buffer count
                  advance (at+fromIntegral count)
            emit !at
              | at >= end = pure (Right ())
              | otherwise = do
                  let count = amount at end
                  master <- Mutable.new (count*2)
                  outputs <- forM selection $ \(target,channel) -> do
                    -- Sleeping tracks leave their zero-initialized tap untouched.
                    samples <- maybe (pure master) (const (Mutable.replicate (count*2) 0)) channel
                    pure (target,channel,samples)
                  Mutable.unsafeWith master $ \buffer ->
                    withTaps table outputs (processTappedBlock runtime plan buffer count table)
                  frozen <- forM outputs $ \(target,_,samples) -> (target,) <$> Vector.unsafeFreeze samples
                  consume at frozen
                  emit (at+fromIntegral count)
        advance 0
        emit start
  where
    admit = do
      prepared <- preparePlan (original {planLoop=Nothing})
      unless (start >= 0 && start < end && end <= renderLength original)
        (Left (AudioError "Render range must be nonempty and inside the song plus its tail"))
      output <- select prepared targets
      pure (prepared,output)
    blockSize = 4096
    amount at limit = fromIntegral (min (fromIntegral blockSize) (limit-at))

-- Pointers cannot outlive the nested unsafeWith calls. Every selected table
-- entry is rebound on every block, including the final short block.
withTaps :: Ptr (Ptr Float) -> [(RenderTarget,Maybe Int,Mutable.IOVector Float)] -> IO () -> IO ()
withTaps _ [] action = action
withTaps table ((_,Nothing,_):rest) action = withTaps table rest action
withTaps table ((_,Just index,samples):rest) action =
  Mutable.unsafeWith samples $ \pointer ->
    pokeElemOff table index pointer >> withTaps table rest action
