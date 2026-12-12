{-# LANGUAGE OverloadedStrings #-}
module Aya.Edit.Protocol
  ( Scope(..), Selection(..), Request(..), Operation(..), Target(..), Action(..), Change(..)
  , parseScope, parseRequest, revision, fingerprint, stampedRequest, editSchema
  , Result, ensure, failure, inside, overlaps, includesClip, includesId
  , includesLane, frameAt, display, decodeAt, only
  ) where

import Aya.Compile (Compilation, compiledTimeline)
import Aya.Conductor (beatToFrame)
import Aya.Project
import Control.Monad (unless, when)
import Data.Aeson hiding (Result)
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Parser, parseEither, JSONPathElement(..))
import Data.Bits (xor)
import qualified Data.ByteString.Lazy as BL
import Data.List (find)
import Data.Maybe (isNothing)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector as Vector
import Data.Word (Word64)
import Numeric (showHex)

type Result a = Either [DomainError] a

failure :: Text -> Text -> Text -> Result a
failure path code = Left . problem path code

ensure :: Bool -> Text -> Text -> Text -> Result ()
ensure valid path code message = unless valid (failure path code message)

display :: Show a => a -> Text
display = Text.pack . show

data Scope = Scope
  { scopeTrack :: Track, scopeStart :: Beat, scopeEnd :: Beat
  , selection :: Selection, scopeJSON :: Object
  }

-- The narrower selectors deliberately remove write capabilities. An empty
-- list must never expand a request to every note on the track.
data Selection = WholeRange | Notes (Maybe Id) (Maybe (Set.Set Id)) | Lane AutomationParameter

data Request = Request
  { requestJSON :: Object, requestScope :: Scope, requestRevision :: Maybe Text
  , operations :: [Operation]
  }

data Operation
  = Rewrite Target Action
  | Add (Maybe Id) Beat Beat Double Double
  | WriteCurve AutomationParameter [Point]

data Target = Selected | One Id

data Action = Modify Change | Delete | Restore

data Change
  = SetFields (Maybe Beat) (Maybe Beat) (Maybe Double) (Maybe Double)
  | Move Beat | TransposeBy Double | InvertAround Double | Mirror
  | ScaleVelocity Double | ScaleGate Beat | ScaleTime Beat
  | Quantize Beat Beat | Ramp Double Double

inside :: Scope -> Beat -> Beat -> Bool
inside s start duration = scopeStart s <= start && start + duration <= scopeEnd s && duration > 0

overlaps :: Scope -> Beat -> Beat -> Bool
overlaps s start duration = start < scopeEnd s && scopeStart s < start + duration

includesClip :: Scope -> Clip -> Bool
includesClip s clip = trackId (scopeTrack s) == clipTrackId clip
  && overlaps s (clipStart clip) (clipLength clip)
  && case selection s of
    Notes (Just target) _ -> clipId clip == target
    _ -> True

includesId :: Scope -> Id -> Bool
includesId s ident = case selection s of
  Notes _ (Just ids) -> Set.member ident ids
  Lane _ -> False
  _ -> True

includesLane :: Scope -> AutomationParameter -> Bool
includesLane s parameter = case selection s of
  Notes _ _ -> False
  Lane p -> p == parameter
  WholeRange -> True

frameAt :: Compilation -> Beat -> Integer
frameAt compiled = beatToFrame (compiledTimeline compiled) . toRational

-- An optimistic concurrency check, never a signature or an access token.
-- Bind to the selection as well, so a pasted reply cannot widen it by typo.
revision :: Project -> Scope -> Text
revision project scope = "edit1-" <> fingerprint (project,area)
  where
    area = (trackId (scopeTrack scope), scopeStart scope, scopeEnd scope, target)
    target = case selection scope of
      WholeRange -> Null
      Notes clip keys -> object ["clipId" .= clip,"noteIds" .= keys]
      Lane p -> object ["parameter" .= p]

fingerprint :: ToJSON a => a -> Text
fingerprint input = Text.pack (showHex digest "")
  where
    digest = BL.foldl' step (14695981039346656037 :: Word64) (encode input)
    step acc byte = (acc `xor` fromIntegral byte) * 1099511628211

stampedRequest :: Text -> Request -> Value
stampedRequest token request = Object $
  KeyMap.insert "revision" (String token) $
  KeyMap.insert "scope" (Object (scopeJSON (requestScope request))) (requestJSON request)

decodeAt :: Text -> (Value -> Parser a) -> Value -> Result a
decodeAt path parse value = case parseEither parse value of
  Left message -> failure path "edit-format" (Text.pack message)
  Right item -> Right item

only :: String -> [Key] -> Object -> Parser ()
only label allowed o = case filter (`notElem` allowed) (KeyMap.keys o) of
  [] -> pure ()
  key:_ -> fail ("Unknown " ++ label ++ " field " ++ show key ++ ". Expected " ++ show allowed)

readBeat :: Value -> Parser Beat
readBeat = parseJSON

atKey :: Object -> Key -> (Value -> Parser a) -> Parser a
atKey o k parse = (o .: k) >>= \v -> parse v <?> Key k

optional :: Object -> Key -> (Value -> Parser a) -> Parser (Maybe a)
optional o k parse = traverse (\v -> parse v <?> Key k) (KeyMap.lookup k o)

parseScope :: Project -> Value -> Result Scope
parseScope project value = do
  (o,tid,begin,end,filterBy) <- decodeAt "scope" (withObject "scope" fields) value
  track <- case find ((==tid) . trackId) (projectTracks project) of
    Just t -> Right t
    Nothing -> failure "scope.trackId" "missing-track" ("Unknown track ID " <> unId tid)
  let writtenScope = if KeyMap.member "start" o
        then KeyMap.insert "start" (toJSON begin) (KeyMap.insert "end" (toJSON end) o)
        else o
      s = Scope track begin end filterBy writtenScope
  ensure (0 <= begin && begin < end && end <= projectLengthBeats project)
    "scope" "edit-range" "Use 0 <= start < end <= lengthBeats, or startBar (first bar = 1) and bars."
  case filterBy of
    Notes (Just _) _ -> ensure (any (includesClip s) (projectClips project))
      "scope.clipId" "missing-clip" "That clip is not on the selected track in this interval."
    _ -> pure ()
  pure s
  where
    fields o = do
      only "scope" ["trackId","start","end","startBar","bars","clipId","noteIds","parameter"] o
      tid <- o .: "trackId"
      (start,end) <- if KeyMap.member "startBar" o || KeyMap.member "bars" o then do
        when (KeyMap.member "start" o || KeyMap.member "end" o) $
          fail "Choose start/end in beats or startBar/bars in bars."
        bar <- o .: "startBar" :: Parser Int
        count <- o .: "bars" :: Parser Int
        let width = fromIntegral (projectBeatsPerBar project)
            first = (fromIntegral bar - 1) * width
        pure (first,first + fromIntegral count * width)
        else (,) <$> atKey o "start" readBeat <*> atKey o "end" readBeat
      clip <- o .:! "clipId"
      ids <- o .:! "noteIds"
      lane <- o .:! "parameter"
      filterBy <- case (clip,ids,lane) of
        (Nothing,Nothing,Nothing) -> pure WholeRange
        (Nothing,Nothing,Just p) -> pure (Lane p)
        (_,_,Just _) -> fail "Use parameter for a track lane without clipId or noteIds."
        (_,Just keys,_) -> do
          let members = Set.fromList keys
          when (null keys || Set.size members /= length keys) $
            fail "noteIds needs distinct resolved IDs. Omit the field to select all notes."
          pure (Notes clip (Just members))
        _ -> pure (Notes clip Nothing)
      pure (o,tid,start,end,filterBy)

parseRequest :: Project -> Value -> Result Request
parseRequest project value = do
  (o,scopeValue,token,steps) <- decodeAt "proposal" (withObject "request" unwrap) value
  scope <- parseScope project scopeValue
  pure (Request o scope token steps)
  where
    unwrap parent = case KeyMap.lookup "request" parent of
      Just inner -> do
        only "report" ["request","revision","beforeCount","afterCount","changes","warnings"] parent
        withObject "report.request" fields inner
      Nothing -> fields parent
    fields o = do
      only "request" ["scope","revision","operations"] o
      scope <- o .: "scope"
      token <- o .:! "revision"
      steps <- atKey o "operations" $ withArray "operations" $ \items -> do
        unless (Vector.length items >= 1 && Vector.length items <= 1024) $
          fail "Use 1 through 1024 operations per proposal."
        traverse (\(i,v) -> parseOperation v <?> Index i) (zip [0..] (Vector.toList items))
      pure (o,scope,token,steps)

finiteNumber :: Value -> Parser Double
finiteNumber v = do
  x <- parseJSON v
  when (isNaN x || isInfinite x) (fail "Expected a finite number")
  pure x

parseOperation :: Value -> Parser Operation
parseOperation = withObject "operation" $ \o -> do
  name <- o .: "op" :: Parser Text
  let fields = only (Text.unpack name) . ("op":)
      time k = atKey o k readBeat
      number k = atKey o k finiteNumber
      action keys parser = do
        fields ("id":keys) o
        target <- maybe Selected One <$> (o .:! "id")
        Rewrite target <$> parser
      change keys parser = action keys (Modify <$> parser)
      multiplier k = do
        x <- number k
        when (x < 0) (fail "Use a non-negative velocity multiplier.")
        pure x
  case name of
    "transpose" -> change ["semitones"] (TransposeBy <$> number "semitones")
    "velocity" -> change ["factor"] (ScaleVelocity <$> multiplier "factor")
    "shift" -> change ["beats"] (Move <$> time "beats")
    "gate" -> change ["factor"] (ScaleGate <$> time "factor")
    "stretch" -> change ["factor"] (ScaleTime <$> time "factor")
    "invert" -> change ["pivot"] (InvertAround <$> number "pivot")
    "reverse" -> change [] (pure Mirror)
    "quantize" -> change ["grid","strength"] $ do
      grid <- time "grid"
      strength <- maybe 1 id <$> optional o "strength" readBeat
      unless (grid > 0 && strength >= 0 && strength <= 1) $
        fail "quantize needs a positive grid and a strength in [0,1]."
      pure (Quantize grid strength)
    "crescendo" -> change ["from","to"] (Ramp <$> multiplier "from" <*> multiplier "to")
    "delete" -> action [] (pure Delete)
    "restore" -> action [] (pure Restore)
    "set" -> change ["start","duration","pitch","velocity"] $ do
      start <- optional o "start" readBeat
      duration <- optional o "duration" readBeat
      pitch <- optional o "pitch" finiteNumber
      velocity <- optional o "velocity" finiteNumber
      when (isNothing start && isNothing duration && isNothing pitch && isNothing velocity) $
        fail "set needs a start, duration, pitch or velocity."
      pure (SetFields start duration pitch velocity)
    "insert" -> do
      fields ["clipId","start","duration","pitch","velocity"] o
      Add <$> o .:! "clipId" <*> time "start" <*> time "duration" <*> number "pitch" <*> number "velocity"
    "automation" -> do
      fields ["parameter","points"] o
      WriteCurve <$> o .: "parameter" <*> atKey o "points" (withArray "points" points)
    _ -> fail ("Unknown edit operation " ++ Text.unpack name ++ ". See edit schema.")
  where
    points xs = do
      when (Vector.length xs > 4096) (fail "Use at most 4096 automation points.")
      traverse (\(i,v) -> parsePoint v <?> Index i) (zip [0..] (Vector.toList xs))
    parsePoint = withObject "point" $ \o -> do
      only "automation point" ["beat","value"] o
      Point <$> o .: "beat" <*> atKey o "value" finiteNumber

editSchema :: Value
editSchema = object
  [ "units" .= String "Absolute quarter-note beats [start,end), as decimal numbers or fractions such as 7/24. Pitches in semitones. Velocity after clip gain in [0,min(1,gain)]."
  , "scope" .= object ["trackId" .= String "bronze-bell","start" .= (8::Int),"end" .= (12::Int)]
  , "selectors" .= String "Or startBar + bars (first bar = 1). Optional clipId and/or nonempty noteIds from query for notes only. Optional parameter for automation only."
  , "workflow" .= String "query returns revision and scope. Send both with operations to propose. Pass its report or stamped request to apply. A new query is required after a change."
  , "merge" .= object
      [ "proposals" .= String "Supply two to six reviewed reports or stamped requests from this exact project. A merged request counts as its original proposals."
      , "conflicts" .= String "Each resolved note ID may change once. Writes to the same automation lane require disjoint ranges and compatible boundary points."
      , "workflow" .= String "Preview the resulting report and pass it to apply. The base project stays unchanged until apply." ]
  , "request" .= object
      ["scope" .= object ["trackId" .= String "bronze-bell","startBar" .= (3::Int),"bars" .= (1::Int)]
      ,"operations" .= [object ["op" .= String "transpose","semitones" .= (0.25::Double)]]]
  , "noteOperations" .= object [Key.fromText name .= String fields | (name,fields) <-
      [ ("set","start?, duration?, pitch?, velocity?"), ("transpose","semitones")
      , ("velocity","factor"), ("gate","factor"), ("shift","beats"), ("stretch","factor")
      , ("reverse",""), ("invert","pivot"), ("quantize","grid, strength? (0..1)")
      , ("crescendo","from, to (velocity multipliers)"), ("delete",""), ("restore","")]]
  , "target" .= String "Optional id on each note operation. Omit to edit the whole selection. No clipping, no changes to shared patterns."
  , "insert" .= object ["op" .= String "insert","clipId" .= String "score.clip.2"
      ,"start" .= (10::Int),"duration" .= String "1/3","pitch" .= (67::Int),"velocity" .= (0.7::Double)]
  , "automation" .= object ["op" .= String "automation","parameter" .= Pan,"points" .= [Point 9 (-0.5),Point 11 0.5]]
  , "limits" .= String "1..1024 operations. Only fully contained notes. Replace interior automation points, protecting endpoint levels. See docs/edit.md."
  ]
