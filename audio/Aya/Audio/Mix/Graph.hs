{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}
-- Private graph representation. Only 'compileMixer' and the read-only
-- observations in Aya.Audio.Mix cross the package boundary.
module Aya.Audio.Mix.Graph where

import Control.Monad (forM, forM_, unless, when)
import Data.Bifunctor (first)
import Data.Bits (xor)
import qualified Data.ByteString as BS
import Data.Char (isAlphaNum)
import Data.Int (Int64)
import Data.List (partition, sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (catMaybes, mapMaybe)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as T
import Data.Word (Word64)

-- | Sparse track overrides, additional buses in stem order, master rack.
data Mixer = Mixer
  { mixTracks :: ![Strip]
  , mixBuses :: ![Strip]
  , mixMaster :: ![Insert]
  } deriving stock (Eq, Show)

defaultMixer :: Mixer
defaultMixer = Mixer [] [] []

data Strip = Strip
  { stripId :: !Text
  , stripOutput :: !Text
  , stripGain :: !Double
  , stripPan :: !Double
  , stripWidth :: !Double
  , stripMute :: !Bool
  , stripSends :: ![Send]
  , stripInserts :: ![Insert]
  } deriving stock (Eq, Show)

defaultStrip :: Text -> Strip
defaultStrip ident = Strip ident "master" 1 0 1 False [] []

data Send = Send
  { sendTo :: !Text
  , sendGain :: !Double
  , sendPre :: !Bool
  } deriving stock (Eq, Show)

data Insert = Insert
  { insertId :: !(Maybe Text)
  , insertBypass :: !Bool
  , insertProcessor :: !Processor
  } deriving stock (Eq, Show)

-- | The two arguments of a pass filter are frequency in Hz and Q.
-- Peak takes an additional gain in dB. Shelves take Hz and dB.
data Processor
  = Highpass !Double !Double
  | Lowpass !Double !Double
  | Peak !Double !Double !Double
  | LowShelf !Double !Double
  | HighShelf !Double !Double
  | Compressor !Detector !Compression
  | DynamicEq !Detector !Dip
  | Reverb !Room
  | Delay !Echo
  | Saturator !Double !Double -- ^ Drive dB, wet fraction.
  | Limiter !Double !Double   -- ^ Sample peak ceiling dBFS, release ms.
  deriving stock (Eq, Show)

data Detector = Detector
  { detectorKey :: !(Maybe Text)
  , thresholdDb :: !Double
  , attackMs :: !Double
  , releaseMs :: !Double
  } deriving stock (Eq, Show)

data Compression = Compression
  { compressionRatio :: !Double
  , compressionKneeDb :: !Double
  , compressionMakeupDb :: !Double
  , compressionMix :: !Double
  } deriving stock (Eq, Show)

data Dip = Dip
  { dipHz :: !Double
  , dipQ :: !Double
  , dipDepthDb :: !Double
  } deriving stock (Eq, Show)

data Room = Room
  { roomDecay :: !Double
  , roomSize :: !Double
  , roomDamping :: !Double
  , roomPreDelayMs :: !Double
  , roomMix :: !Double
  } deriving stock (Eq, Show)

data Echo = Echo
  { echoMs :: !Double
  , echoFeedback :: !Double
  , echoPingPong :: !Double
  , echoDamping :: !Double
  , echoMix :: !Double
  } deriving stock (Eq, Show)

maxMixTracks, maxMixBuses, maxInserts, maxSpatial, maxSends, masterSlot :: Int
maxMixTracks = 64
maxMixBuses = 16
maxInserts = 64
maxSpatial = 8
maxSends = 64
masterSlot = maxMixTracks + maxMixBuses

data MixFault
  = CapacityExceeded !Int
  | InvalidName !Text
  | DuplicateName !Text
  | UnknownSource !Text
  | UnknownBus !Text
  | DuplicateRoute !Text
  | OutOfRange !Double !Double
  | FeedbackLoop ![Text]
  | StateIdentityCollision
  deriving stock (Eq, Show)

data MixError = MixError { mixPath :: !Text, mixFault :: !MixFault }
  deriving stock (Eq, Show)

describeMixError :: MixError -> Text
describeMixError (MixError path fault) = path <> ": " <> case fault of
  CapacityExceeded limit -> "capacity is " <> shown limit
  InvalidName name -> "invalid or reserved ID " <> name
  DuplicateName name -> "duplicate ID " <> name
  UnknownSource name -> "no track or bus named " <> name
  UnknownBus name -> "no bus named " <> name
  DuplicateRoute name -> "output and send target the same bus " <> name
  OutOfRange lo hi -> "expected a finite value in " <> shown lo <> ".." <> shown hi
  FeedbackLoop names -> "routing or sidechain cycle blocks " <> T.intercalate ", " names
  StateIdentityCollision -> "state identity collision, rename an insert or channel"

shown :: Show a => a -> Text
shown = T.pack . show

-- Physical slots depend on the original arrays, evaluation order does not.
-- No name lookup survives into the signal path.
data MixPlan = MixPlan
  { graphBuses :: ![Text]
  , graphNodes :: ![Node]
  , graphFingerprint :: !Word64
  , graphTail :: !Int64
  } deriving stock (Eq, Show)

data Node = Node
  { nodeSlot :: !Int
  , nodeName :: !Text
  , nodeOutput :: !(Maybe Int)
  , nodeGain :: !Double
  , nodePan :: !Double
  , nodeWidth :: !Double
  , nodeMuted :: !Bool
  , nodeSends :: ![Tap]
  , nodeRack :: ![Stage]
  } deriving stock (Eq, Show)

data Tap = Tap { tapSlot :: !Int, tapGain :: !Double, tapPre :: !Bool }
  deriving stock (Eq, Show)

data Stage = Stage
  { stageIdentity :: !Word64
  , stageKey :: !(Maybe Int)
  , stageProcessor :: !Processor
  } deriving stock (Eq, Show)

busIds :: MixPlan -> [Text]
busIds = graphBuses

busIndex :: MixPlan -> Text -> Maybe Int
busIndex plan name = lookup name (zip (busIds plan) [0..])

mixerTailFrames :: MixPlan -> Int64
mixerTailFrames = graphTail

-- | (Track ID, effective mute) in the audio plan's original array order.
compileMixer :: [(Text, Bool)] -> Mixer -> Either Text MixPlan
compileMixer tracks = first describeMixError . compileMixerDetailed tracks

type Check = Either MixError

capacity :: Text -> Int -> [a] -> Check ()
capacity path limit xs = unless (null (drop limit xs)) (Left (MixError path (CapacityExceeded limit)))

unique :: Text -> [Text] -> Check ()
unique path = go Set.empty
  where
    go _ [] = pure ()
    go seen (name:rest)
      | Set.member name seen = Left (MixError path (DuplicateName name))
      | otherwise = go (Set.insert name seen) rest

validName :: Text -> Text -> Check ()
validName path name =
  unless (not (T.null name) && T.length name <= 96 && T.all allowed name)
    (Left (MixError path (InvalidName name)))
  where allowed c = isAlphaNum c || c `elem` ("-_." :: String)

range :: Text -> Double -> Double -> Double -> Check ()
range path lo hi value = unless (lo <= value && value <= hi) (Left (MixError path (OutOfRange lo hi)))

isSpatial :: Processor -> Bool
isSpatial Reverb{} = True
isSpatial Delay{} = True
isSpatial _ = False

compileMixerDetailed :: [(Text, Bool)] -> Mixer -> Check MixPlan
compileMixerDetailed tracks mixer = do
  let overrides = mixTracks mixer
      buses = mixBuses mixer
      names = map stripId buses
      trackNames = map fst tracks
      tracksById = Map.fromList (zip trackNames [0..])
      busesById = Map.fromList (zip names [maxMixTracks..])
      overrideMap = Map.fromList [(stripId s,s) | s <- overrides]
  capacity "tracks" maxMixTracks tracks
  capacity "mixer.tracks" maxMixTracks overrides
  capacity "mixer.buses" maxMixBuses buses
  unique "mixer.channels" (trackNames ++ names)
  unique "mixer.tracks" (map stripId overrides)
  forM_ overrides $ \s -> unless (Map.member (stripId s) tracksById)
    (Left (MixError "mixer.tracks" (UnknownSource (stripId s))))
  forM_ names $ \name -> do
    validName "mixer.buses" name
    when (name == "master") (Left (MixError "mixer.buses" (InvalidName name)))
  let trackStrips = [(slot, muted, Map.findWithDefault (defaultStrip name) name overrideMap)
                    | (slot, (name, muted)) <- zip [0..] tracks]
      busStrips = [(slot, False, s) | (slot,s) <- zip [maxMixTracks..] buses]
      sources = Map.union tracksById busesById
  nodes <- forM (trackStrips ++ busStrips) $ \(slot, muted, s) ->
    compileStrip sources busesById slot muted s
  master <- compileRack sources "mixer.master" (mixMaster mixer)
  let allNodes = nodes ++ [Node masterSlot "master" Nothing 1 0 1 False [] master]
      stages = concatMap nodeRack allNodes
      identities = map stageIdentity stages
      -- A storage permutation only rebinds input and stem indices. Preserve
      -- the summation order and avoid a needless transport transition.
      canonical = (sortOn fst tracks, sortOn stripId overrides, sortOn stripId buses, mixMaster mixer)
      fingerprint = if mixer == defaultMixer then 0 else hashText (shown canonical)
      inserts = mixMaster mixer ++ concatMap stripInserts (overrides ++ buses)
      order n = (nodeSlot n >= maxMixTracks,nodeName n)
  capacity "mixer.inserts" maxInserts inserts
  capacity "mixer.spatial" maxSpatial (filter (isSpatial . insertProcessor) inserts)
  capacity "mixer.sends" maxSends (concatMap nodeSends nodes)
  unless (Set.size (Set.fromList identities) == length identities)
    (Left (MixError "mixer.inserts" StateIdentityCollision))
  ordered <- schedule (sortOn order allNodes)
  pure (MixPlan names ordered fingerprint (tailFrames ordered))

compileStrip :: Map.Map Text Int -> Map.Map Text Int -> Int -> Bool -> Strip -> Check Node
compileStrip sources buses slot muted s = do
  let name = stripId s
      path = (if slot < maxMixTracks then "mixer.tracks." else "mixer.buses.") <> name
      toBus field dest = maybe (Left (MixError (path <> field) (UnknownBus dest))) Right (Map.lookup dest buses)
      sends = stripSends s
  range (path <> ".gain") 0 4 (stripGain s)
  range (path <> ".pan") (-1) 1 (stripPan s)
  range (path <> ".width") 0 2 (stripWidth s)
  output <- if stripOutput s == "master" then pure masterSlot else toBus ".output" (stripOutput s)
  capacity (path <> ".sends") 8 sends
  unique (path <> ".sends") (map sendTo sends)
  taps <- forM sends $ \send -> do
    target <- toBus ".sends" (sendTo send)
    when (output == target) (Left (MixError (path <> ".sends") (DuplicateRoute (sendTo send))))
    range (path <> ".sends." <> sendTo send <> ".gain") 0 2 (sendGain send)
    pure (Tap target (sendGain send) (sendPre send))
  rack <- compileRack sources path (stripInserts s)
  pure Node { nodeSlot = slot, nodeName = name, nodeOutput = Just output
            , nodeGain = stripGain s, nodePan = stripPan s, nodeWidth = stripWidth s
            , nodeMuted = muted || stripMute s, nodeSends = taps, nodeRack = rack }

compileRack :: Map.Map Text Int -> Text -> [Insert] -> Check [Stage]
compileRack sources channel inserts = do
  let path = channel <> ".inserts"
      ids = mapMaybe insertId inserts
  capacity path 12 inserts
  unique path ids
  mapM_ (validName path) ids
  fmap catMaybes $ forM (zip [0 :: Int ..] inserts) $ \(index,entry) -> do
    let ident = maybe ("#" <> shown index) ("@" <>) (insertId entry)
        processor = insertProcessor entry
        here = path <> "[" <> shown index <> "]"
        identity = hashText (shown (channel, ident, stateFamily processor))
    key <- validateProcessor here processor
    slot <- forM key $ \name ->
      maybe (Left (MixError (here <> ".key") (UnknownSource name))) Right (Map.lookup name sources)
    pure (if insertBypass entry then Nothing else Just (Stage identity slot processor))

-- Filter memories are only compatible for identical coefficients. Time-based
-- units retain their ring history under gain/decay changes and rerouting.
stateFamily :: Processor -> Text
stateFamily processor = case processor of
  Reverb _ -> "room"
  Delay _ -> "echo"
  Compressor detector _ -> "compressor:" <> shown (detectorKey detector)
  DynamicEq detector dip -> "dynamic:" <> shown (detectorKey detector,dip)
  Limiter{} -> "limiter"
  Saturator{} -> "saturator"
  _ -> shown processor

hashText :: Text -> Word64
hashText = max 1 . BS.foldl' (\h b -> (h `xor` fromIntegral b) * 1099511628211)
  14695981039346656037 . T.encodeUtf8

validateProcessor :: Text -> Processor -> Check (Maybe Text)
validateProcessor path processor = case processor of
  Highpass hz q -> noKey (frequency hz >> quality q)
  Lowpass hz q -> noKey (frequency hz >> quality q)
  Peak hz q db -> noKey (frequency hz >> quality q >> gain db)
  LowShelf hz db -> noKey (frequency hz >> gain db)
  HighShelf hz db -> noKey (frequency hz >> gain db)
  Compressor detector (Compression ratio knee makeup wet) -> do
    check "ratio" 1 40 ratio
    check "kneeDb" 0 24 knee
    check "makeupDb" (-24) 24 makeup
    mix wet
    detection detector
  DynamicEq detector (Dip hz q depth) -> do
    frequency hz
    quality q
    check "depthDb" 0 24 depth
    detection detector
  Reverb (Room decay size damping pre wet) -> noKey $ do
    check "decay" 0.15 12 decay
    check "size" 0.4 2 size
    check "damping" 0 1 damping
    check "preDelayMs" 0 250 pre
    mix wet
  Delay (Echo ms feedback cross damping wet) -> noKey $ do
    check "ms" 1 2000 ms
    check "feedback" 0 0.88 feedback
    check "pingPong" 0 1 cross
    check "damping" 0 1 damping
    mix wet
  Saturator drive wet -> noKey (check "driveDb" 0 36 drive >> mix wet)
  Limiter ceilingLevel release -> noKey (check "ceilingDb" (-24) 0 ceilingLevel >> check "releaseMs" 5 3000 release)
  where
    noKey action = action >> pure Nothing
    check field = range (path <> "." <> field)
    frequency = check "hz" 20 20000
    quality = check "q" 0.1 16
    gain = check "gainDb" (-24) 24
    mix = check "mix" 0 1
    detection (Detector key threshold attack release) = do
      check "thresholdDb" (-80) 0 threshold
      check "attackMs" 0.1 250 attack
      check "releaseMs" 5 3000 release
      pure key

-- All audio and control edges refer to the same sample. A send or detector
-- cannot silently read last frame's output to break a cycle.
schedule :: [Node] -> Check [Node]
schedule nodes = go Set.empty [] nodes
  where
    audio = Map.fromListWith Set.union
      [(target, Set.singleton (nodeSlot n)) | n <- nodes, target <- destinations n]
    ready seen n = Map.findWithDefault Set.empty (nodeSlot n) audio `Set.isSubsetOf` seen
      && all (`Set.member` seen) (mapMaybe stageKey (nodeRack n))
    go _ acc [] = pure (reverse acc)
    go seen acc pending = case partition (ready seen) pending of
      ([],_) -> Left (MixError "mixer" (FeedbackLoop (map nodeName pending)))
      (now,rest) -> go (Set.union seen (Set.fromList (map nodeSlot now))) (reverse now ++ acc) rest

destinations :: Node -> [Int]
destinations n = maybe id (:) (nodeOutput n) (map tapSlot (nodeSends n))

-- Propagate the longest audible path. A detector dependency does not add
-- its own sound. Tail is an export estimate down to roughly -120 dB.
tailFrames :: [Node] -> Int64
tailFrames nodes = ceiling (48000 * Map.findWithDefault 0 masterSlot (foldl' propagate Map.empty nodes))
  where
    propagate tails n =
      let input = Map.findWithDefault 0 (nodeSlot n) tails
          output = input + sum (map (tailSeconds . stageProcessor) (nodeRack n))
          next = Map.insert (nodeSlot n) output tails
      in foldl' (\m target -> Map.insertWith max target output m) next (destinations n)
    tailSeconds p = case p of
      Reverb room | roomMix room > 0 -> roomPreDelayMs room / 1000 + 2 * roomDecay room + 0.25
      Delay echo | echoMix echo > 0 ->
        let echoes = if echoFeedback echo == 0 then 0 else ceiling (log 1e-6 / log (echoFeedback echo)) :: Int
        in echoMs echo * fromIntegral (1 + echoes) / 1000 + 0.01
      Highpass hz q -> ring hz q
      Lowpass hz q -> ring hz q
      Peak hz q db -> ring hz (q * 10 ** (db / 40))
      DynamicEq _ dip -> ring (dipHz dip) (dipQ dip)
      LowShelf hz _ -> ring hz 2
      HighShelf hz _ -> ring hz 2
      Saturator{} -> 1 / 48000
      _ -> 0
    ring hz q = 5 * max (1 / q) q / min hz (24000 - hz)
