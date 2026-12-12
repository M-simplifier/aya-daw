{-# LANGUAGE OverloadedStrings #-}
module Audition (AuditionRequest, audition, auditionSchema) where

import qualified Aya.Audio as Audio
import Aya.Audio (Frame)
import qualified Aya.Audio.Wave as Wave
import Aya.Compile (compiledProject, compiledTimeline)
import qualified Aya.Conductor as Clock
import Aya.Project (DomainError, problem, projectId)
import qualified Aya.Session as Session
import Control.Exception (bracket, mask_)
import Control.Monad (unless)
import Data.Aeson
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Pair, Parser, JSONPathElement(Key))
import qualified Data.ByteString.Lazy as LBS
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import qualified Data.Map.Strict as Map
import Data.Ratio (denominator, numerator)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Vector as Boxed
import qualified Data.Vector.Storable as Samples
import Data.Word (Word8, Word32)
import Foreign (Ptr, allocaBytes)
import System.Directory (createDirectory, createDirectoryIfMissing, doesPathExist, makeAbsolute, pathIsSymbolicLink, renameDirectory)
import System.FilePath ((</>), dropTrailingPathSeparator, isValid, takeDirectory, takeFileName)
import System.IO (Handle, IOMode(WriteMode), hClose, openBinaryFile)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.IO.Temp (withTempDirectory)

data Coordinate = Beats !Rational | Seconds !Rational | Frames !Integer
data Position = Absolute !Coordinate | Cue !Text !(Maybe Coordinate)
data Selection = Selection !(Maybe Text) !Position !Position
newtype AuditionRequest = AuditionRequest [Selection]

instance FromJSON AuditionRequest where
  parseJSON = fields "audition request" ["windows"] $ \o -> AuditionRequest <$> o .: "windows"

instance FromJSON Selection where
  parseJSON = fields "audition window" ["label", "start", "end"] $ \o -> do
    label <- o .:! "label"
    case label of
      Just name | Text.length name > labelLimit -> fail "label must have at most 200 characters" <?> Key "label"
      _ -> Selection label <$> o .: "start" <*> o .: "end"

instance FromJSON Position where
  parseJSON = withObject "audition position" $ \o -> do
    unit <- o .: "unit"
    if (unit :: Text) == "cue"
      then do
        only ["unit", "name", "offset"] o
        Cue <$> o .: "name" <*> o .:! "offset"
      else Absolute <$> parseJSON (Object o)

instance FromJSON Coordinate where
  parseJSON = fields "audition coordinate" ["unit", "value"] $ \o -> do
    unit <- o .: "unit"
    value <- o .: "value"
    case (unit :: Text) of
      "beats" -> Beats <$> time value
      "seconds" -> Seconds <$> time value
      "frames" -> Frames <$> (wholeFrame value <?> Key "value")
      _ -> fail "Choose beats, seconds or frames (cue is available for window endpoints)" <?> Key "unit"
    where
      time value = Clock.parseTimeRational "value" value <?> Key "value"
      wholeFrame value@(Number _) = do
        n <- Clock.parseTimeRational "frame" value
        if denominator n == 1 then pure (numerator n) else fail "Use a whole frame number"
      wholeFrame _ = fail "Use a whole frame number"

fields :: String -> [Key] -> (Object -> Parser a) -> Value -> Parser a
fields name allowed parse = withObject name $ \o -> only allowed o >> parse o

only :: [Key] -> Object -> Parser ()
only allowed o = case filter (`notElem` allowed) (KeyMap.keys o) of
  [] -> pure ()
  unexpected:_ -> fail "Unexpected field" <?> Key unexpected

labelLimit, windowLimit :: Int
labelLimit = 200
windowLimit = 512

bundleLimit :: Integer
bundleLimit = 4 * 1024 * 1024 * 1024

data Window = Window
  { windowLabel :: !(Maybe Text)
  , windowStart :: !Frame
  , windowEnd :: !Frame
  }

windowFrames :: Window -> Frame
windowFrames window = windowEnd window - windowStart window

waveName :: Int -> FilePath
waveName index = "window-" ++ replicate (3 - length digits) '0' ++ digits ++ ".wav"
  where digits = show (index + 1)

prepare :: Clock.Timeline -> Frame -> AuditionRequest -> Either [DomainError] (Boxed.Vector Window)
prepare timeline available (AuditionRequest selections) = do
  require (not (null selections)) "windows" "empty" "Specify at least one audition window."
  require (length selections <= windowLimit) "windows" "capacity"
    ("An audition accepts at most " <> decimal windowLimit <> " windows. Split this request into batches.")
  windows <- traverse resolve (zip [0 :: Int ..] selections)
  require (sum (map fileBytes windows) <= bundleLimit) "windows" "bundle-size"
    "Audition WAVs would exceed 4 GiB in total. Shorten the windows or split the request into batches."
  pure (Boxed.fromList windows)
  where
    markers = Map.fromList [(Clock.resolvedMarkerName marker, marker) | marker <- Clock.timelineMarkers timeline]
    resolve (index, Selection label start end) = do
      let path = "windows[" <> decimal index <> "]"
      first <- resolvePosition timeline markers available (path <> ".start") start
      past <- resolvePosition timeline markers available (path <> ".end") end
      require (first < past) path "empty-range" "Start must precede end by at least one frame."
      let window = Window label first past
      require (fileBytes window - 8 <= toInteger (maxBound :: Word32)) path "riff-size"
        "This WAV exceeds the RIFF limit. Choose a shorter window."
      pure window
    -- The shared encoder writes 44 header bytes and two 24-bit samples per frame.
    fileBytes window = 44 + 6 * toInteger (windowFrames window)

resolvePosition :: Clock.Timeline -> Map.Map Text Clock.ResolvedMarker -> Frame -> Text -> Position
                -> Either [DomainError] Frame
resolvePosition timeline markers available path position = do
  (base, offset) <- case position of
    Absolute coordinate -> pure (Nothing, coordinate)
    Cue name displacement -> case Map.lookup name markers of
      Nothing -> Left (problem (path <> ".name") "unknown-cue"
        ("Unknown cue " <> name <> ". See project marker names in aya-score conductor PROJECT.aya."))
      Just marker -> pure (Just marker, maybe (Frames 0) id displacement)
  frame <- case offset of
    Beats amount -> resolve amount base Clock.resolvedMarkerBeat (Clock.beatToFrame timeline)
    Seconds amount -> resolve amount base Clock.resolvedMarkerSeconds Clock.secondsToFrame
    Frames amount -> resolve amount base Clock.resolvedMarkerFrame id
  require (frame <= toInteger available) path "bounds"
    ("Time is outside this render (frames 0 through " <> decimal available <> ", including the tail).")
  pure (fromInteger frame)
  where
    resolve :: (Num a, Ord a) => a -> Maybe Clock.ResolvedMarker -> (Clock.ResolvedMarker -> a)
            -> (a -> Integer) -> Either [DomainError] Integer
    resolve offset base markerPosition toFrame = do
      let time = maybe 0 markerPosition base + offset
      require (time >= 0) path "bounds" "Time falls before the start of the project."
      pure (toFrame time)

require :: Bool -> Text -> Text -> Text -> Either [DomainError] ()
require valid path code message = unless valid (Left (problem path code message))

decimal :: Show a => a -> Text
decimal = Text.pack . show

audition :: FilePath -> Session.Prepared -> AuditionRequest -> IO (Either [DomainError] Value)
audition requested (compilation, plan) request = case prepare (compiledTimeline compilation) available request of
  Left errors -> pure (Left errors)
  Right windows -> do
    result <- tryIOError $ publish requested $ \directory -> do
      rendered <- writeWindows directory plan windows
      case rendered of
        Left (Audio.AudioError message) -> pure (Left (problem "windows" "render" message))
        Right (stats, files) -> do
          let report = object
                [ "version" .= (1 :: Int), "project" .= projectId (compiledProject compilation)
                , "sampleRate" .= Audio.sampleRate, "channels" .= (2 :: Int), "bitsPerSample" .= (24 :: Int)
                , "availableFrames" .= available, "windows" .= files, "stats" .= seekReport stats
                ]
          LBS.writeFile (directory </> "manifest.json") (encode report <> "\n")
          pure (Right report)
    pure $ either (Left . problem "output" "io" . decimal) id result
  where available = Audio.renderLength plan

-- Publish only after every WAV and the manifest are closed.
publish :: FilePath -> (FilePath -> IO (Either [DomainError] Value)) -> IO (Either [DomainError] Value)
publish requested produce
  | null name || name == "." || name == ".." || not (isValid requested) =
      pure (Left (problem "output" "path" "Choose a new named audition directory."))
  | otherwise = do
      destination <- dropTrailingPathSeparator <$> makeAbsolute requested
      ifVacant destination $ do
        let parent = takeDirectory destination
        createDirectoryIfMissing True parent
        withTempDirectory parent ".aya-audition-" $ \staging -> do
          let bundle = staging </> "bundle"
          createDirectory bundle
          result <- produce bundle
          case result of
            Left errors -> pure (Left errors)
            Right report -> ifVacant destination $ do
              renameDirectory bundle destination
              pure (Right report)
  where
    name = takeFileName (dropTrailingPathSeparator requested)
    ifVacant destination action = do
      exists <- doesPathExist destination
      occupied <- if exists then pure True else do
        link <- tryIOError (pathIsSymbolicLink destination)
        case link of
          Right isLink -> pure isLink
          Left failure | isDoesNotExistError failure -> pure False
                       | otherwise -> ioError failure
      if occupied then pure (Left (problem "output" "exists" "Choose an audition directory that does not already exist."))
        else action

data Meter = Meter !Float !Frame

data Sink
  = Awaiting !Int ![Value]
  | Writing !Int !Handle !Frame !Meter ![Value]

writeWindows :: FilePath -> Audio.AudioPlan -> Boxed.Vector Window
             -> IO (Either Audio.AudioError (Audio.SeekStats, [Value]))
writeWindows directory plan windows = bracket (newIORef (Awaiting 0 [])) closeOpen $ \state ->
  -- streamWindows promises blocks of at most 4096 stereo frames.
  allocaBytes (4096 * 6) $ \scratch -> do
    let spans = [(windowStart w, windowEnd w) | w <- Boxed.toList windows]
    result <- Audio.streamWindows plan spans [Audio.RawMaster] (writeBlock directory windows state scratch)
    case result of
      Left failure -> pure (Left failure)
      Right stats -> do
        completed <- readIORef state
        case completed of
          Awaiting index reports | index == Boxed.length windows -> pure (Right (stats, reverse reports))
          _ -> ioError (userError "Audition renderer finished with incomplete windows.")
  where
    closeOpen state = do
      sink <- readIORef state
      case sink of
        Awaiting _ _ -> pure ()
        Writing _ handle _ _ _ -> hClose handle

writeBlock :: FilePath -> Boxed.Vector Window -> IORef Sink -> Ptr Word8 -> Int -> Frame
           -> [(Audio.RenderTarget, Samples.Vector Float)] -> IO ()
writeBlock directory windows state scratch index frame targets = case (windows Boxed.!? index, targets) of
  (Just window, [(Audio.RawMaster, samples)]) -> do
    let (count, extra) = Samples.length samples `quotRem` 2
        next = frame + fromIntegral count
    unless (count > 0 && count <= 4096 && extra == 0 && next <= windowEnd window) badBlock
    sink <- readIORef state
    (handle, meter, reports) <- case sink of
      Awaiting number done | number == index && frame == windowStart window -> mask_ $ do
        file <- openBinaryFile (directory </> waveName index) WriteMode
        let origin = Meter 0 0
        writeIORef state (Writing index file frame origin done)
        Wave.writeWaveHeader file (windowFrames window)
        pure (file, origin, done)
      Writing number file expected previous done | number == index && frame == expected -> pure (file, previous, done)
      _ -> badBlock
    unless (Samples.all finite samples) (ioError (userError "Audition render contains a non-finite sample."))
    Samples.unsafeWith samples $ \values -> Wave.writePCM24Block handle values scratch count
    let !updated = Samples.foldl' measure meter samples
    if next == windowEnd window
      then mask_ $ do
        hClose handle
        writeIORef state (Awaiting (index + 1) (windowReport index window updated : reports))
      else writeIORef state (Writing index handle next updated reports)
  _ -> badBlock
  where
    finite sample = not (isNaN sample || isInfinite sample)
    measure (Meter peak clips) sample = Meter (max peak (abs sample)) (clips + if abs sample > 1 then 1 else 0)
    badBlock = ioError (userError "Audition renderer returned an unexpected block.")

windowReport :: Int -> Window -> Meter -> Value
windowReport index window (Meter peak clips) = object
  [ "index" .= index, "label" .= windowLabel window, "file" .= waveName index
  , "startFrame" .= windowStart window, "endFrame" .= windowEnd window, "frames" .= windowFrames window
  , "startSeconds" .= seconds (windowStart window), "endSeconds" .= seconds (windowEnd window)
  , "duration" .= seconds (windowFrames window), "peak" .= peak, "clippedSamples" .= clips
  ]
  where seconds frame = fromRational (Clock.frameToSeconds frame) :: Double

seekReport :: Audio.SeekStats -> Value
seekReport stats = object
  [ "emittedFrames" .= Audio.emittedFrames stats, "replayedFrames" .= Audio.replayedFrames stats
  , "checkpointRestores" .= Audio.checkpointRestores stats, "checkpointBytes" .= Audio.checkpointBytes stats
  ]

auditionSchema :: Value
auditionSchema = object
  [ "$schema" .= ("https://json-schema.org/draft/2020-12/schema" :: Text)
  , "title" .= ("Aya audition request" :: Text), "type" .= ("object" :: Text)
  , "additionalProperties" .= False, "required" .= (["windows"] :: [Text])
  , "properties" .= object ["windows" .= object
      [ "type" .= ("array" :: Text), "minItems" .= (1 :: Int), "maxItems" .= windowLimit
      , "description" .= ("Audition windows in listening order. Start is inclusive and end is exclusive. Repeated and overlapping windows are allowed." :: Text)
      , "items" .= record ["start", "end"] ["start" .= position, "end" .= position, "label" .= label] ]]
  , "examples" .= [object ["windows" .= [object ["label" .= ("Lead-in" :: Text),
        "start" .= examplePosition "seconds" (1.25 :: Double), "end" .= examplePosition "seconds" (3.5 :: Double)]]],
      object ["windows" .= [object ["label" .= ("Reflection" :: Text),
        "start" .= aroundReflection "-1/2", "end" .= aroundReflection "1/2"]]]]
  ]
  where
    record :: [Text] -> [Pair] -> Value
    record required properties = object
      [ "type" .= ("object" :: Text), "additionalProperties" .= False, "required" .= required
      , "properties" .= object properties ]
    label = object ["type" .= ("string" :: Text), "maxLength" .= labelLimit]
    position = object ["oneOf" .= (coordinate ++ [cue])]
    coordinate =
      [ record ["unit", "value"] ["unit" .= object ["enum" .= (["beats", "seconds"] :: [Text])],
          "value" .= object ["oneOf" .= [kind "number",
              object ["type" .= ("string" :: Text), "pattern" .= ("^[+-]?[0-9]+/\\+?0*[1-9][0-9]*$" :: Text)]]]]
      , record ["unit", "value"] ["unit" .= constant "frames", "value" .= kind "integer"]
      ]
    cue = record ["unit", "name"]
      [ "unit" .= constant "cue", "name" .= object
          ["type" .= ("string" :: Text), "description" .= ("Case-sensitive project marker name from aya-score conductor." :: Text)]
      , "offset" .= object ["oneOf" .= coordinate,
          "description" .= ("Signed displacement from the cue. Beats and seconds are added before rounding to a frame." :: Text)] ]
    kind name = object ["type" .= (name :: Text)]
    constant unit = object ["const" .= (unit :: Text)]
    examplePosition unit n = object ["unit" .= (unit :: Text), "value" .= n]
    aroundReflection n = object ["unit" .= ("cue" :: Text), "name" .= ("Reflection" :: Text),
      "offset" .= examplePosition "beats" (n :: Text)]
