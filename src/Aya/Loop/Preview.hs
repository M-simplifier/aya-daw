{-# LANGUAGE OverloadedStrings #-}
-- | A closed walk through the mixes. Sample the actual delivery files,
-- so a game can reproduce an audition without knowing anything about DSP.
module Aya.Loop.Preview
  ( Path, pathSchema, Route, resolvePath, renderPreview ) where

import Aya.Audio (Frame)
import Aya.Conductor (Timeline)
import Aya.Export.Region (FrameSpan(..), require, resolvePosition, spanLength)
import Aya.Export.Request (Position(..), coordinateSchema, enum, fields, identifier,
                           parseCoordinate, record, units)
import Aya.Export.Wave (WaveLayout, seekWaveFrame, writeWaveHeader)
import Aya.Project (DomainError)
import Control.Monad (forM_, unless)
import Data.Aeson (FromJSON(..), Value, object, (.:), (.=))
import qualified Data.ByteString as BS
import Data.ByteString.Builder (Builder, hPutBuilder, int16LE)
import Data.Int (Int16)
import Data.List.NonEmpty (NonEmpty(..))
import qualified Data.List.NonEmpty as NE
import Data.Text (Text)
import System.FilePath ((</>))
import System.IO (Handle, IOMode(ReadMode, WriteMode), withBinaryFile)

newtype Path = Path (NonEmpty (Position, Text))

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
              , "prefixItems" .= [coordinateSchema kind, identifier] ]
          ]
      ]
  | (unit,kind) <- units ]]

-- | Nonempty, strictly increasing local offsets with the first state
-- repeated as a virtual endpoint, one past the last audible sample.
newtype Route = Route (NonEmpty (Frame,Text))

resolvePath :: Timeline -> FrameSpan -> [Text] -> Path -> Either [DomainError] Route
resolvePath timeline selected states (Path points) = do
  require (NE.length points <= maxPoints) "path" "capacity" "Use at most 512 points"
  let resolve (pos,key) = do
        require (key `elem` states) "path" "unknown-state" ("Unknown state: " <> key)
        at <- resolvePosition timeline (endFrame selected) "path.points" pos
        pure (at - firstFrame selected,key)
  offsets@((start,initial) :| _) <- traverse resolve points
  require (start == 0) "path" "start" "Start the path at the start of the selected range"
  let closed = offsets <> ((spanLength selected,initial) :| [])
  forM_ (segments closed) $ \((a,_),(b,_)) ->
    require (a < b) "path" "order" "Place points in increasing frames strictly before the end"
  pure (Route closed)

segments :: NonEmpty a -> [(a,a)]
segments xs = zip (NE.toList xs) (NE.tail xs)

renderPreview :: WaveLayout -> FilePath -> (Text -> FilePath) -> Route -> IO Value
renderPreview layout folder filename (Route route) = do
  let name = "preview.wav"
      open key at action = withBinaryFile (folder </> filename key) ReadMode $ \h ->
        seekWaveFrame layout h at >> action h
  withBinaryFile (folder </> name) WriteMode $ \out -> do
    writeWaveHeader layout out
    forM_ (segments route) $ \((a,left),(b,right)) ->
      open left a $ \src ->
        if left == right
        then stream out (b-a) src Nothing
        else open right a $ \dest -> stream out (b-a) src (Just dest)
  pure $ object
    [ "name" .= name
    , "points" .= [object ["offsetFrame" .= i, "state" .= key] | (i,key) <- NE.toList route] ]

stream :: Handle -> Frame -> Handle -> Maybe Handle -> IO ()
stream output duration src dest = go 0
  where
    go i | i >= duration = pure ()
         | otherwise = do
             let n = min 4096 (duration-i)
                 bytes = 4 * fromIntegral n
                 readBlock h = do
                   xs <- BS.hGet h bytes
                   unless (BS.length xs == bytes) (ioError (userError "Short loop mix"))
                   pure xs
             a <- readBlock src
             case dest of
               Nothing -> BS.hPut output a
               Just h -> do
                 b <- readBlock h
                 hPutBuilder output (interpolate duration i a b)
             go (i+n)

-- Int64 has room for a PCM16 code times any RIFF frame count.
-- One rational interpolation, nearest integer with ties toward +infinity.
interpolate :: Frame -> Frame -> BS.ByteString -> BS.ByteString -> Builder
interpolate width offset a b = go 0 offset
  where
    sample xs p = fromIntegral (fromIntegral (BS.index xs p)
                    + 256 * fromIntegral (BS.index xs (p+1)) :: Int16)
    channel p t =
      let num = (width-t) * sample a p + t * sample b p
      in int16LE (fromIntegral ((num + width `quot` 2) `div` width))
    go p t | p >= BS.length a = mempty
           | otherwise = channel p t <> channel (p+2) t <> go (p+4) (t+1)
