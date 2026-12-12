{-# LANGUAGE OverloadedStrings #-}
module FieldCommand (run) where

import Aya.Audio.Types (sampleRate)
import Aya.Audio.Wave (writePCM24Block, writeWaveHeader)
import Aya.Field
import Control.Monad (unless, when)
import Data.Aeson (Value, eitherDecodeStrict', encode, object, (.=))
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as Lazy
import Data.Char (toLower)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Vector.Storable as V
import Foreign.Marshal.Alloc (allocaBytes)
import System.Directory (canonicalizePath, createDirectoryIfMissing, renameFile)
import System.Exit (ExitCode(ExitFailure), exitWith)
import System.FilePath ((</>), equalFilePath, takeDirectory, takeExtension)
import System.IO (IOMode(ReadMode,WriteMode), stderr, stdout, withBinaryFile)
import System.IO.Error (tryIOError)
import System.IO.Temp (withTempDirectory)

run :: [String] -> IO ()
run args = case args of
  ["help"] -> putStr usage
  ["--help"] -> putStr usage
  ["render",input,output] -> execute input output Nothing
  ["render",input,output,name] -> execute input output (Just (T.pack name))
  _ -> failure 2 "usage" [FieldProblem "command" (T.pack usage)]
  where
    usage = unlines
      [ "aya-score field render SCENE.json OUTPUT.wav [GROUP]"
      , "  Synthesize stereo 48 kHz PCM24. A group keeps the full scene clock."
      , "  Sources: wind, rain, brook, breaker, drop, wade, shingle, breath, resonance."
      , "  See docs/field.md for curves, bounds and examples." ]
    execute input output name = do
      result <- tryIOError (render input output name)
      case result of
        Left err -> failure 1 "io" [FieldProblem "field" (T.pack (show err))]
        Right report -> Lazy.hPut stdout (encode report <> "\n")

failure :: Int -> Text -> [FieldProblem] -> IO a
failure code tag issues = do
  let item (FieldProblem path message) = object
        ["path" .= path, "code" .= tag, "message" .= T.take 600 message]
  Lazy.hPut stderr (encode (object
    ["errors" .= map item (take 16 issues), "truncated" .= not (null (drop 16 issues))]) <> "\n")
  exitWith (ExitFailure code)

render :: FilePath -> FilePath -> Maybe Text -> IO Value
render input output name = do
  src <- canonicalizePath input
  dst <- canonicalizePath output
  when (equalFilePath src dst || map toLower (takeExtension output) /= ".wav") $
    failure 1 "path" [FieldProblem "output" "Choose a .wav path different from the input."]
  let cap = 4 * 1024 * 1024
  raw <- withBinaryFile input ReadMode (\h -> BS.hGet h (cap+1))
  when (BS.length raw > cap) $
    failure 1 "capacity" [FieldProblem "input" "Scene exceeds 4 MiB."]
  scene <- case eitherDecodeStrict' (fromMaybe raw (BS.stripPrefix "\239\187\191" raw)) of
    Left msg -> failure 1 "parse" [FieldProblem "input" (T.pack msg)]
    Right x -> pure x
  full <- either (failure 1 "scene") pure (prepareField scene)
  plan <- case name of
    Nothing -> pure full
    Just groupName -> case selectGroup groupName full of
      Nothing -> failure 1 "group" [FieldProblem "group" ("Choose one of " <> T.intercalate ", " (fieldGroups full))]
      Just picked -> pure picked
  let samples = renderField plan
      peak = V.foldl' (\p x -> max p (abs x)) 0 samples
  unless (V.all (\x -> not (isNaN x || isInfinite x)) samples) $
    failure 1 "nonfinite" [FieldProblem "field" "Non-finite audio. No WAV was written."]
  when (peak > 1) $ failure 1 "overload" [FieldProblem "gain"
    ("Peak " <> T.pack (show peak) <> " exceeds 1. For a peak near 0.90, set scene gain to " <>
      T.pack (show (fieldGain scene * 0.90 / realToFrac peak)) <> ".")]
  let dir = takeDirectory output
  createDirectoryIfMissing True dir
  withTempDirectory dir ".aya-field-" $ \tmp -> do
    let path = tmp </> "field.wav"
    withBinaryFile path WriteMode $ \h -> do
      writeWaveHeader h (fromIntegral (fieldFrames plan))
      let block = 4096
      allocaBytes (block*6) $ \buffer -> do
        let write offset
              | offset >= fieldFrames plan = pure ()
              | otherwise = do
                  let n = min block (fieldFrames plan-offset)
                  V.unsafeWith (V.slice (2*offset) (2*n) samples) $ \ptr ->
                    writePCM24Block h ptr buffer n
                  write (offset+n)
        write 0
    renameFile path output
  pure $ object
    [ "file" .= output, "sampleRate" .= sampleRate, "channels" .= (2 :: Int)
    , "bitsPerSample" .= (24 :: Int), "frames" .= fieldFrames plan
    , "peak" .= peak, "groups" .= fieldGroups plan ]
