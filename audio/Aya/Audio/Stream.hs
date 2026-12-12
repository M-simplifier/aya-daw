{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Random access to simultaneous outputs of a linear, stateful bounce.
module Aya.Audio.Stream
  ( RenderTarget(..), renderLength, streamAudio
  , SeekStats(..), streamWindows, SeekIndex, buildSeekIndex, seekFrames, streamIndexed
  , chooseFrames
  ) where

import qualified Aya.Audio.Checkpoint as Checkpoint
import Aya.Audio.Kernel
import Aya.Audio.Mix (busIndex)
import Aya.Audio.Plan
import Aya.Audio.Types
import Control.Exception (bracket)
import Control.Monad (forM, forM_, unless, when)
import Data.List (findIndex)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Vector.Storable as Vector
import qualified Data.Vector.Storable.Mutable as Mutable
import Data.Word (Word8)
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

-- | Emit one half-open frame interval of the full, non-looping render.
-- Starts at frame zero internally. See 'streamWindows' for buffer ownership.
streamAudio :: AudioPlan -> Frame -> Frame -> [RenderTarget]
            -> (Frame -> [(RenderTarget, Vector.Vector Float)] -> IO ())
            -> IO (Either AudioError ())
streamAudio original start end targets consume =
  fmap (fmap (const ())) (streamWindows original [(start,end)] targets (const consume))

-- | Work actually done in a single call. Replayed frames include the first
-- pre-roll but exclude frames emitted to the sink and work building a prior
-- index. Bytes count detached checkpoint payloads only.
data SeekStats = SeekStats
  { emittedFrames :: !Frame
  , replayedFrames :: !Frame
  , checkpointRestores :: !Int
  , checkpointBytes :: !Int
  } deriving (Eq, Show)

type Window = (Frame,Frame)
type Sink = Int -> Frame -> [(RenderTarget,Vector.Vector Float)] -> IO ()
type History = Map.Map Frame (Checkpoint.Snapshot Runtime)

-- | Frozen history of exactly one validated plan. No mutable runtime,
-- device, open handle or sample blocks are held. Independent readers may
-- render different taps, even concurrently.
data SeekIndex = SeekIndex !PreparedPlan !History

-- | Actual positions available without re-running earlier samples. Includes
-- zero. Positions refer to the next frame, also within the effect tail.
seekFrames :: SeekIndex -> [Frame]
seekFrames (SeekIndex _ history) = Map.keys history

-- | Advance once to selected positions. Duplicate hints are free. Keeps
-- up to 64 positive checkpoints within 128 MiB of snapshot payload per
-- index. When hints exceed capacity, minimize the worst pre-roll in frames
-- at those hints for the number of slots reserved. Any frame is still legal.
buildSeekIndex :: AudioPlan -> [Frame] -> IO (Either AudioError SeekIndex)
buildSeekIndex original hints = case admit of
  Left failure -> pure (Left failure)
  Right prepared -> withSession prepared $ \session -> do
    trail <- startIndex session hints
    let end = foldl' max 0 (pending trail)
    finished <- advance session (discard session) end trail
    pure (Right (SeekIndex prepared (saved finished)))
  where
    admit = do
      prepared <- prepareOfflinePlan original
      let total = renderLength original
      forM_ hints $ \frame -> unless (frame >= 0 && frame < total)
        (Left (AudioError "Checkpoint must lie inside the song plus its tail"))
      pure prepared

-- | Render nonempty @[start,end)@ intervals in request order, including
-- overlaps, repeats and backwards jumps. Output is precisely a concatenation
-- of slices of one from-zero bounce. The callback receives the zero-based
-- window number, absolute source frame and requested taps in order. Each
-- block owns immutable interleaved stereo buffers of 1..4096 frames and may
-- be retained. All requests are checked before the first callback. Exceptions
-- from the sink propagate after resource cleanup.
--
-- Checkpoints are taken on the first crossing, without an extra pass.
-- Forward disjoint ranges require none. For repeated calls use 'streamIndexed'.
streamWindows :: AudioPlan -> [Window] -> [RenderTarget] -> Sink
              -> IO (Either AudioError SeekStats)
streamWindows original windows targets consume = case prepareOfflinePlan original of
  Left failure -> pure (Left failure)
  Right prepared -> runWindows prepared begin windows targets consume
  where
    begin session = case revisited 0 windows of
      [] -> pure (Trail 0 Map.empty [])
      hints -> startIndex session hints
    revisited !_ [] = []
    revisited !high ((start,end):rest)
      | start < high = start : later
      | otherwise = later
      where later = revisited (max high end) rest

-- | As 'streamWindows', reading a reusable index. Edits require a new
-- index. No source plan argument means a checkpoint cannot cross edits.
streamIndexed :: SeekIndex -> [Window] -> [RenderTarget] -> Sink
              -> IO (Either AudioError SeekStats)
streamIndexed (SeekIndex prepared history) =
  runWindows prepared (const (pure (Trail 0 history [])))

-- Runtime pointers never leave withSession. The logical position advances
-- through the tail even though the transport itself stops at the song end.
data Session = Session !PreparedPlan !Runtime !(Ptr Word8) !(Mutable.IOVector Float)
data Trail = Trail { position :: !Frame, saved :: !History, pending :: ![Frame] }

blockSize :: Int
blockSize = 4096

withSession :: PreparedPlan -> (Session -> IO a) -> IO a
withSession prepared action = withOfflineRuntime $ \runtime ->
  bracket (mallocBytes (preparedBytes prepared)) free $ \plan -> do
    writePlan plan prepared
    installPlan runtime plan
    applyCommand runtime plan 1 0 0 0 0 0
    scratch <- Mutable.new (blockSize*2)
    action (Session prepared runtime plan scratch)

startIndex :: Session -> [Frame] -> IO Trail
startIndex (Session prepared runtime _ _) hints = do
  origin <- captureHistory prepared runtime
  let remaining = 128 * 1024 * 1024 - Checkpoint.snapshotBytes origin
      slots = min 64 (remaining `quot` historyBound prepared)
      marks = chooseFrames slots (Set.toAscList (Set.fromList hints))
  pure (Trail 0 (Map.singleton 0 origin) marks)

-- For maximum permitted lag d, the first uncovered hint h must have a
-- predecessor in [h-d,h]. Placing it at h covers at least as many later
-- hints as any earlier choice. Feasibility is monotone in d.
chooseFrames :: Int -> [Frame] -> [Frame]
chooseFrames slots hints
  | fits exact = exact
  | otherwise = search 1 (foldl' max 0 hints)
  where
    exact = cover 0
    fits = null . drop slots
    cover lag = go 0 hints
      where
        go !_ [] = []
        go !at (h:rest)
          | h-at <= lag = go at rest
          | otherwise = h : go h rest
    search !lo !hi
      | lo == hi = cover lo
      | fits (cover mid) = search lo mid
      | otherwise = search (mid+1) hi
      where mid = lo + (hi-lo) `quot` 2

runWindows :: PreparedPlan -> (Session -> IO Trail) -> [Window] -> [RenderTarget]
           -> Sink -> IO (Either AudioError SeekStats)
runWindows prepared begin windows targets consume = case admit of
  Left failure -> pure (Left failure)
  Right selection -> withSession prepared $ \session ->
    bracket (callocArray tapCount) free $ \table -> do
      let play _ !trail !sent !skipped !restores [] =
            let bytes = Map.foldl' (\n point -> n + Checkpoint.snapshotBytes point) 0 (saved trail)
            in pure (Right (SeekStats sent skipped restores bytes))
          play !i !trail !sent !skipped !restores ((start,end):rest) = do
            (ready,from) <- seek session start trail
            let output = emit session table selection (consume i)
            next <- advance session output end ready
            play (i+1) next (sent + (end-start)) (skipped + (start-from))
              (restores + fromEnum (from /= position trail)) rest
      first <- begin session
      play 0 first 0 0 0 windows
  where
    admit = do
      when (null windows) (Left (AudioError "Choose at least one render window"))
      let total = renderLength (preparedSource prepared)
      forM_ windows $ \(start,end) ->
        unless (start >= 0 && start < end && end <= total)
          (Left (AudioError "Render range must be nonempty and inside the song plus its tail"))
      select prepared targets

seek :: Session -> Frame -> Trail -> IO (Trail,Frame)
seek session@(Session _ runtime _ _) start trail = do
  let here = position trail
  from <- case Map.lookupLE start (saved trail) of
    Just (at,snapshot) | start < here || at > here ->
      Checkpoint.restore snapshot runtime >> pure at
    _ -> pure here
  ready <- advance session (discard session) start (trail {position=from})
  pure (ready,from)

-- The next unvisited mark lies ahead of every saved point. A rewind can
-- never skip a pending capture. Only DSP calls are split, never the state.
advance :: Session -> (Frame -> Int -> IO ()) -> Frame -> Trail -> IO Trail
advance (Session prepared runtime _ _) process end = go
  where
    go trail@(Trail at history marks)
      | mark:rest <- marks, mark == at = do
          snapshot <- captureHistory prepared runtime
          go (Trail at (Map.insert at snapshot history) rest)
      | at == end = pure trail
      | otherwise = do
          let stop = case marks of [] -> end; next:_ -> min next end
              count = min blockSize (fromIntegral (stop-at))
          when (count <= 0) (fail "Inconsistent offline checkpoint order")
          process at count
          go (Trail (at+fromIntegral count) history marks)

discard :: Session -> Frame -> Int -> IO ()
discard (Session _ runtime plan scratch) _ count =
  Mutable.unsafeWith scratch $ \buffer -> processBlock runtime plan buffer count

emit :: Session -> Ptr (Ptr Float) -> [Selection]
     -> (Frame -> [(RenderTarget,Vector.Vector Float)] -> IO ())
     -> Frame -> Int -> IO ()
emit (Session _ runtime plan _) table selection consume at count = do
  master <- Mutable.new (count*2)
  outputs <- forM selection $ \(target,channel) -> do
    -- Sleeping tracks leave their zero-initialized tap untouched.
    samples <- maybe (pure master) (const (Mutable.replicate (count*2) 0)) channel
    pure (target,channel,samples)
  Mutable.unsafeWith master $ \buffer ->
    withTaps table outputs (processTappedBlock runtime plan buffer count table)
  frozen <- forM outputs $ \(target,_,samples) -> (target,) <$> Vector.unsafeFreeze samples
  consume at frozen

-- Pointers cannot outlive the nested unsafeWith calls. Every selected table
-- entry is rebound on every block, including the final short block.
withTaps :: Ptr (Ptr Float) -> [(RenderTarget,Maybe Int,Mutable.IOVector Float)] -> IO () -> IO ()
withTaps _ [] action = action
withTaps table ((_,Nothing,_):rest) action = withTaps table rest action
withTaps table ((_,Just index,samples):rest) action =
  Mutable.unsafeWith samples $ \pointer ->
    pokeElemOff table index pointer >> withTaps table rest action
