{-# LANGUAGE OverloadedStrings #-}
-- | A closed walk through the mixes. Sample the actual delivery files,
-- so a game can reproduce an audition without knowing anything about DSP.
module Aya.Loop.Preview
  ( Path, pathSchema, Route, resolvePath, previewInfo, renderPreview ) where

import Aya.Audio (Frame)
import Aya.Conductor (Timeline)
import Aya.Export.Region (FrameSpan(..), require, resolvePosition, spanLength)
import Aya.Export.Request (Position(..), coordinateSchema, enum, fields, identifier,
                           parseCoordinate, record, units)
import Aya.Export.Wave (WaveLayout, seekWaveFrame, writeWaveHeader)
import Aya.Project (DomainError)
import Control.Monad (forM_, unless)
import Data.Aeson (FromJSON(..), ToJSON(..), Value(String), object, (.:), (.=))
import qualified Data.ByteString as BS
import Data.ByteString.Builder (Builder, hPutBuilder, int16LE)
import Data.Int (Int16)
import Data.List.NonEmpty (NonEmpty(..))
import qualified Data.List.NonEmpty as NE
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import Foreign.Marshal.Utils (withMany)
import System.FilePath ((</>))
import System.IO (Handle, IOMode(ReadMode, WriteMode), withBinaryFile)

-- The spelling of a waypoint survives in the manifest. A solo is just
-- a vertex of the same simplex as a multi-way blend.
data Mix = Solo !Text | Blend !(Map.Map Text Int)

instance FromJSON Mix where
  parseJSON (String key) = pure (Solo key)
  parseJSON value = Blend <$> parseJSON value

instance ToJSON Mix where
  toJSON (Solo key) = String key
  toJSON (Blend shares) = toJSON shares

weights :: Mix -> Map.Map Text Int
weights (Solo key) = Map.singleton key 100
weights (Blend shares) = shares

mixSchema :: Value
mixSchema = object ["oneOf" .=
  [ identifier
  , object [ "type" .= String "object", "minProperties" .= (1 :: Int), "maxProperties" .= (9 :: Int)
           , "description" .= String "Percentages by state ID, adding up to 100. Omit zero weights."
           , "propertyNames" .= identifier
           , "additionalProperties" .= object
               ["type" .= String "integer", "minimum" .= (1 :: Int), "maximum" .= (100 :: Int)] ]
  ]]

newtype Path = Path (NonEmpty (Position, Mix))

instance FromJSON Path where
  parseJSON = fields "loop path" ["unit","points"] $ \o -> do
    unit <- o .: "unit"
    let point (t,key) = (,key) . Position unit <$> parseCoordinate unit "points" t
    Path <$> (o .: "points" >>= traverse point)

maxPoints :: Int
maxPoints = 512

pathSchema :: Value
pathSchema = object ["oneOf" .=
  [ record ["unit","points"]
      [ "unit" .= enum [unit]
      , "points" .= object
          [ "type" .= ("array" :: Text), "minItems" .= (1 :: Int), "maxItems" .= maxPoints
          , "items" .= object
              [ "type" .= ("array" :: Text), "minItems" .= (2 :: Int), "maxItems" .= (2 :: Int)
              , "prefixItems" .= [coordinateSchema kind, mixSchema] ]
          ]
      ]
  | (unit,kind) <- units ]]

-- | Nonempty, strictly increasing local offsets with the first state
-- repeated as a virtual endpoint, one past the last audible sample.
newtype Route = Route (NonEmpty (Frame,Mix))

resolvePath :: Timeline -> FrameSpan -> [Text] -> Path -> Either [DomainError] Route
resolvePath timeline selected states (Path points) = do
  require (NE.length points <= maxPoints) "path" "capacity" "Use at most 512 points"
  let resolve (pos,mix) = do
        let shares = weights mix
        forM_ (Map.keys shares) $ \key ->
          require (key `elem` states) "path" "unknown-state" ("Unknown state: " <> key)
        require (all (\x -> x > 0 && x <= 100) shares && sum shares == 100)
          "path.points" "weights" "Use positive integer percentages adding up to 100"
        at <- resolvePosition timeline (endFrame selected) "path.points" pos
        pure (at - firstFrame selected,mix)
  offsets@((start,initial) :| _) <- traverse resolve points
  require (start == 0) "path" "start" "Start the path at the start of the selected range"
  let closed = offsets <> ((spanLength selected,initial) :| [])
  forM_ (segments closed) $ \((a,_),(b,_)) ->
    require (a < b) "path" "order" "Place points in increasing frames strictly before the end"
  pure (Route closed)

segments :: NonEmpty a -> [(a,a)]
segments xs = zip (NE.toList xs) (NE.tail xs)

previewInfo :: Route -> Value
previewInfo (Route route) = object
  [ "name" .= previewName
  , "points" .= [object ["offsetFrame" .= i, "state" .= mix] | (i,mix) <- NE.toList route] ]

previewName :: FilePath
previewName = "preview.wav"

-- Join the supports of the endpoints. A state present in both contributes
-- one ramp and needs only one open stream.
data Ramp a = Ramp !Frame !Frame !a deriving (Functor, Foldable, Traversable)

ramps :: Mix -> Mix -> [Ramp Text]
ramps left right =
  [ Ramp (at left key) (at right key) key
  | key <- Map.keys (Map.union (weights left) (weights right)) ]
  where
    at mix key = fromIntegral (Map.findWithDefault 0 key (weights mix))

renderPreview :: WaveLayout -> FilePath -> (Text -> FilePath) -> Route -> IO ()
renderPreview layout folder filename (Route route) =
  withBinaryFile (folder </> previewName) WriteMode $ \out -> do
    writeWaveHeader layout out
    forM_ (segments route) $ \((a,left),(b,right)) ->
      withMany (open a) (ramps left right) (stream out (b-a))
  where
    open offset (Ramp l r key) action =
      withBinaryFile (folder </> filename key) ReadMode $ \h -> do
        seekWaveFrame layout h offset
        action (Ramp l r h)

stream :: Handle -> Frame -> [Ramp Handle] -> IO ()
stream output duration inputs = go 0
  where
    go i | i >= duration = pure ()
         | otherwise = do
             let n = min 4096 (duration-i)
                 bytes = 4 * fromIntegral n
                 readBlock h = do
                   xs <- BS.hGet h bytes
                   unless (BS.length xs == bytes) (ioError (userError "Short loop mix"))
                   pure xs
             blocks <- traverse (traverse readBlock) inputs
             case blocks of
               [Ramp _ _ xs] -> BS.hPut output xs
               _ -> hPutBuilder output (interpolate duration i bytes blocks)
             go (i+n)

-- The total weight is 100 * width, so even at the RIFF limit the
-- numerator fits Int64. Round just once, with ties toward +infinity.
interpolate :: Frame -> Frame -> Int -> [Ramp BS.ByteString] -> Builder
interpolate width offset bytes blocks = go 0 offset
  where
    sample xs p = fromIntegral (fromIntegral (BS.index xs p)
                    + 256 * fromIntegral (BS.index xs (p+1)) :: Int16)
    channel p t =
      let add acc (Ramp x y xs) = acc + sample xs p * ((width-t)*x + t*y)
          num = foldl' add 0 blocks
      in int16LE (fromIntegral ((num + 50*width) `div` (100*width)))
    go p t | p >= bytes = mempty
           | otherwise = channel p t <> channel (p+2) t <> go (p+4) (t+1)
