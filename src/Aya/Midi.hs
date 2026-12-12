{-# LANGUAGE OverloadedStrings #-}
module Aya.Midi (importMidi, exportMidi) where

import Aya.Compile
import qualified Aya.Conductor as Clock
import Aya.Project hiding (Bend)
import Control.Monad (foldM, unless, when)
import Data.Binary.Get hiding (label, remaining)
import Data.Binary.Put
import Data.Bits
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.List (nub, sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust)
import Data.Ratio ((%))
import Data.Scientific (fromFloatDigits)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import Data.Text.Encoding.Error (lenientDecode)
import Data.Word

type Tick = Integer
data Message = On Int Int Int | Off Int Int | Tempo Int | Program Int Int
  | Bend Int Int | Control Int Int Int | TrackName Text | Ignored
  deriving (Eq,Show)
data Event = Event { eventTick :: Tick,eventTrack :: Int,eventOrder :: Int,eventMessage :: Message }
  deriving (Eq,Show)

readMidi :: Get (Int,[Event])
readMidi = do
  header <- getByteString 4; unless (header == "MThd") (fail "MThd header required")
  size <- getWord32be; unless (size >= 6 && size <= 1024) (fail "Invalid MIDI header size")
  format <- getWord16be; unless (format <= 1) (fail "Only SMF type 0 and type 1 are supported")
  tracks <- getWord16be; when (tracks == 0 || tracks > 256 || format == 0 && tracks /= 1) (fail "Invalid MIDI track count")
  division <- getWord16be; when (division == 0 || testBit division 15) (fail "SMPTE time division is not supported; use PPQN")
  skip (fromIntegral size - 6)
  chunks <- forMIndexed (fromIntegral tracks) $ \index -> do
    label <- getByteString 4; unless (label == "MTrk") (fail "MTrk chunk required")
    bytes <- getWord32be; when (bytes > 8*1024*1024) (fail "MIDI track exceeds 8 MiB")
    content <- getLazyByteString (fromIntegral bytes)
    case runGetOrFail (readTrack index) content of
      Left (_,_,message) -> fail message
      Right (_,_,events) -> pure events
  remaining <- isEmpty; unless remaining (fail "Unexpected bytes after MIDI tracks")
  pure (fromIntegral division,sortOn (\e -> (eventTick e,eventTrack e,eventOrder e)) (concat chunks))
  where forMIndexed count action = mapM action [0 .. count - 1]

readTrack :: Int -> Get [Event]
readTrack track = go 0 Nothing 0
  where
    go tick running count = do
      empty <- isEmpty
      if empty then pure [] else do
        when (count > 100000) (fail "MIDI event capacity exceeded")
        delta <- variableLength
        firstByte <- getWord8
        (status,firstData) <- if firstByte < 0x80
          then case running of Nothing -> fail "Running status without a channel message"; Just status -> pure (status,Just firstByte)
          else pure (firstByte,Nothing)
        let nextTick = tick + fromIntegral delta; channel = fromIntegral (status .&. 15)
            dataByte = case firstData of Just value -> pure value; Nothing -> sevenBit
            next message nextRunning = (Event nextTick track count message :) <$> go nextTick nextRunning (count+1)
        case status .&. 0xf0 of
          0x80 -> do key <- dataByte; _ <- sevenBit; next (Off channel (fromIntegral key)) (Just status)
          0x90 -> do key <- dataByte; velocity <- sevenBit
                     next (if velocity == 0 then Off channel (fromIntegral key) else On channel (fromIntegral key) (fromIntegral velocity)) (Just status)
          0xa0 -> dataByte >> sevenBit >> next Ignored (Just status)
          0xb0 -> do parameter <- dataByte; value <- sevenBit; next (Control channel (fromIntegral parameter) (fromIntegral value)) (Just status)
          0xc0 -> do program <- dataByte; next (Program channel (fromIntegral program)) (Just status)
          0xd0 -> dataByte >> next Ignored (Just status)
          0xe0 -> do low <- dataByte; high <- sevenBit; next (Bend channel (fromIntegral low + 128 * fromIntegral high)) (Just status)
          _ | status == 0xff -> do
                kind <- getWord8; size <- variableLength
                when (size > 1024*1024) (fail "MIDI meta-event exceeds 1 MiB")
                when (kind == 0x51 && size /= 3) (fail "Set Tempo needs three bytes")
                payload <- getByteString size
                let message = case kind of
                      0x51 -> Tempo (BS.foldl' (\a b -> a*256 + fromIntegral b) 0 payload)
                      0x03 -> TrackName (Text.decodeUtf8With lenientDecode payload)
                      _ -> Ignored
                if kind == 0x2f then pure [Event nextTick track count Ignored] else next message Nothing
            | status == 0xf0 || status == 0xf7 -> do size <- variableLength; skip size; next Ignored Nothing
            | otherwise -> fail "Unsupported MIDI system event"
    sevenBit = do value <- getWord8; when (value > 127) (fail "Invalid MIDI data byte"); pure value

variableLength :: Get Int
variableLength = go 0 0
  where go count value = do
          when (count >= (4 :: Int)) (fail "MIDI variable-length value exceeds four bytes")
          byte <- getWord8
          let result = value * 128 + fromIntegral (byte .&. 127)
          if testBit byte 7 then go (count+1) result else pure result

data Channel = Channel { channelProgram :: Int,channelBend :: Int,channelRange :: Double
  , channelSustain :: Bool,channelRpnMSB :: Int,channelRpnLSB :: Int }
  deriving (Eq,Show)
defaultChannel :: Channel
defaultChannel = Channel 0 8192 2 False 127 127
data OpenNote = OpenNote { openChannel :: Int,openKey :: Int,openTick :: Tick,openTrack :: Int
  , openPitch :: Double,openVelocity :: Double,openInstrument :: Instrument,openReleased :: Bool }
  deriving (Eq,Show)
data Finished = Finished OpenNote Tick deriving (Eq,Show)
data ImportState = ImportState { channels :: Map.Map Int Channel,openNotes :: [OpenNote],finishedNotes :: [Finished],importWarnings :: [Text] }

importMidi :: Text -> BS.ByteString -> Either [DomainError] (Project,[Text])
importMidi name bytes
  | BS.length bytes > 8*1024*1024 = Left (problem "midi" "capacity" "MIDIファイルは8 MiBまでです。")
  | otherwise = case runGetOrFail readMidi (LBS.fromStrict bytes) of
      Left (_,_,message) -> Left (problem "midi" "midi-format" (Text.pack message))
      Right (_,_,(division,events)) -> do
        let tempoEvents = [(eventTick e,us) | e <- events,Tempo us <- [eventMessage e]]
        unless (all ((>0) . snd) tempoEvents) (Left (problem "midi.tempo" "tempo" "0のテンポを含むMIDIは読み込めません。"))
        let tempoByTick = Map.fromList tempoEvents
            initialBpm = bpmFromMicros (Map.findWithDefault 500000 0 tempoByTick)
            tempo = min 300 (max 30 (fromRational initialBpm))
            tempoChanges =
              [Clock.TempoChange (beatAtTick t) bpm
              | (t, us) <- Map.toAscList tempoByTick
              , let bpm = bpmFromMicros us
              , t /= 0 || bpm /= toRational (fromFloatDigits tempo)]
            state = foldl' importEvent (ImportState Map.empty [] [] []) events
            endTick = maximum (fromIntegral division : map eventTick events)
            completed = finishedNotes state ++ [Finished note (max endTick (openTick note + 1)) | note <- openNotes state]
            beatAtTick t = t % fromIntegral division
            time = beat . beatAtTick
            groups = nub [(openTrack note,openChannel note,openInstrument note) | Finished note _ <- completed]
            lengthBeats = fromInteger (ceiling (maximum (time endTick : [time end | Finished _ end <- completed]) / 4)) * 4
            groupNotes group = [Note (Id ("midi-note-" <> number index)) (time (openTick note)) (time end - time (openTick note)) (openPitch note) (openVelocity note)
              | (index,Finished note end) <- zip [0 :: Int ..] completed,(openTrack note,openChannel note,openInstrument note) == group]
            sourceName source = case [value | e <- events,eventTrack e == source,TrackName value <- [eventMessage e],not (Text.null value)] of
              value:_ -> Text.take 100 value; [] -> "MIDI " <> number (source+1)
            track index (source,_,instrument) = (defaultTrack (Id ("midi-track-" <> number index)) (sourceName source) instrument) {trackGain=0.6}
            patternValue index group = Pattern (Id ("midi-pattern-" <> number index)) ("取込音型 " <> number (index+1)) lengthBeats (groupNotes group) Nothing []
            clip index _ = Clip (Id ("midi-clip-" <> number index)) (Id ("midi-track-" <> number index)) (Id ("midi-pattern-" <> number index)) 0 lengthBeats 0 1
            project = emptyProject {projectId=Id "midi-import-project",projectName=Text.take 200 (if Text.null name then "MIDI取込み" else name),projectTempo=tempo,
              projectConductor=Clock.emptyConductor {Clock.conductorTempos=tempoChanges},
              projectLengthBeats=lengthBeats,projectLoop=Loop False 0 (min 16 lengthBeats),projectTracks=zipWith track [0 :: Int ..] groups,
              projectPatterns=zipWith patternValue [0 :: Int ..] groups,projectClips=zipWith clip [0 :: Int ..] groups}
            warnings = nub ("MIDI音色はAyaの内蔵音色へ近い種類で割り当てます。音色・ミックス・SysEx・圧力情報の完全な再現ではありません。"
              : importWarnings state
              ++ ["同じティックに複数のテンポがあり、トラックとイベント順の最後の指定を使いました。" | Map.size tempoByTick < length tempoEvents]
              ++ ["終端まで離鍵のない音は、ファイル終端で離鍵しました。" | not (null (openNotes state))])
        _ <- compileProject project
        pure (project,warnings)
  where bpmFromMicros us = 60000000 % fromIntegral us

number :: Show a => a -> Text
number = Text.pack . show

importEvent :: ImportState -> Event -> ImportState
importEvent state event = case eventMessage event of
  On channel key velocity ->
    let current = channelAt channel
        pitch = fromIntegral key + fromIntegral (channelBend current - 8192) / 8192 * channelRange current
        instrument = if channel == 9 then drumInstrument key else gmInstrument (channelProgram current)
        note = OpenNote channel key (eventTick event) (eventTrack event) pitch (fromIntegral velocity / 127) instrument False
    in state {openNotes=openNotes state ++ [note]}
  Off channel key -> releaseOne channel key
  Program channel program -> update channel (\current -> current {channelProgram=program})
  Bend channel value -> (update channel (\current -> current {channelBend=value}))
    {importWarnings=importWarnings state ++ ["発音中のピッチベンドは発音開始時の音高へ固定しました。連続ベンドはWAVで受け渡してください。" | any ((==channel) . openChannel) (openNotes state)]}
  Control channel parameter value -> case parameter of
    64 -> let updated = update channel (\current -> current {channelSustain=value >= 64})
          in if value >= 64 then updated else releaseHeld channel updated
    101 -> update channel (\current -> current {channelRpnMSB=value})
    100 -> update channel (\current -> current {channelRpnLSB=value})
    6 | channelRpnMSB (channelAt channel) == 0 && channelRpnLSB (channelAt channel) == 0 -> update channel (\current -> current {channelRange=fromIntegral value})
    38 | channelRpnMSB (channelAt channel) == 0 && channelRpnLSB (channelAt channel) == 0 -> update channel (\current -> current {channelRange=fromIntegral (floor (channelRange current) :: Int) + fromIntegral value/100})
    120 -> releaseAll channel
    123 -> releaseAll channel
    _ -> state
  _ -> state
  where
    channelAt channel = Map.findWithDefault defaultChannel channel (channels state)
    update channel f = state {channels=Map.insert channel (f (channelAt channel)) (channels state)}
    releaseOne channel key =
      let matches note = openChannel note == channel && openKey note == key && not (openReleased note)
          (before,after) = break matches (openNotes state)
      in case after of
        [] -> state
        note:rest | channelSustain (channelAt channel) -> state {openNotes=before ++ [note {openReleased=True}] ++ rest}
                  | otherwise -> state {openNotes=before ++ rest,finishedNotes=Finished note (eventTick event):finishedNotes state}
    releaseHeld channel current =
      let held note = openChannel note == channel && openReleased note
      in current {openNotes=filter (not . held) (openNotes current),finishedNotes=[Finished note (eventTick event) | note <- openNotes current,held note] ++ finishedNotes current}
    releaseAll channel = state {openNotes=filter ((/=channel) . openChannel) (openNotes state),
      finishedNotes=[Finished note (eventTick event) | note <- openNotes state,openChannel note == channel] ++ finishedNotes state}

gmInstrument :: Int -> Instrument
gmInstrument program | program >= 0 && program <= 3 = Piano
                     | program >= 32 && program <= 39 = Bass
                     | program >= 40 && program <= 43 = Bowed
                     | program >= 52 && program <= 54 = Choir
                     | program >= 88 && program <= 95 = Pad
                     | program >= 80 && program <= 87 = Lead
                     | program >= 8 && program <= 15 = Bell
                     | program == 98 = Glass
                     | otherwise = Pluck
drumInstrument :: Int -> Instrument
drumInstrument key | key `elem` [35,36] = Kick | key `elem` [38,40] = Snare | otherwise = Hat

data MidiOut = MidiOut Integer Int [Word8] deriving (Eq,Show)

exportMidi :: Compilation -> Either [DomainError] (BS.ByteString,[Text])
exportMidi compilation = do
  (tempos,quantizedTempo) <- midiTempos (compiledTimeline compilation) endBeat
  (_,events) <- foldM allocate ([],[]) audible
  let initial = [MidiOut 0 0 [0xb0+fromIntegral channel,parameter,value]
          | channel <- [0..15 :: Int],channel /= 9,(parameter,value) <- [(101,0),(100,0),(6,2),(38,0),(101,127),(100,127)]]
      ordered = sortOn (\(MidiOut position order _) -> (position,order)) (tempos ++ initial ++ events)
      content = runPut (writeTrack (midiTick endBeat) ordered)
      file = runPut $ do putByteString "MThd"; putWord32be 6; putWord16be 0; putWord16be 1; putWord16be (fromIntegral exportDivision)
                         putByteString "MTrk"; putWord32be (fromIntegral (LBS.length content)); putLazyByteString content
      warnings = ["SMF type 0、960 PPQNで書き出します。音色はGM近似です。ミックス・エフェクト・素材音声・オートメーションはWAVに含めてください。",
        "微分音は音ごとのMIDIチャンネルと±2半音のピッチベンドで保持します。受信側のRPN対応が必要で、同時に15の旋律声までです。"]
        ++ ["1を超えるクリップ強度はMIDIの最大ベロシティへ変換しました。WAVは元の強度を保持します。" | any ((>1) . resolvedVelocity) audible]
        ++ ["テンポ変更の位置または速度をMIDIのティックとマイクロ秒単位に丸めました。" | quantizedTempo]
  pure (LBS.toStrict file,warnings)
  where
    project = compiledProject compilation
    endBeat = toRational (projectLengthBeats project)
    table = Map.fromList [(trackId track,track) | track <- projectTracks project]
    solo = any trackSolo (projectTracks project)
    audible = [note | note <- resolvedNotes (compiledResolved compilation),Just track <- [Map.lookup (resolvedTrackId note) table],
      not (trackMute track),not solo || trackSolo track,resolvedVelocity note > 0]
    tick = midiTick . toRational
    allocate (active,events) note = do
      let track = Map.lookup (resolvedTrackId note) table
          instrument = maybe Pluck trackInstrument track
          drumKey = percussionKey instrument
          percussion = isJust drumKey
          start = tick (resolvedStart note); end = tick (resolvedStart note + resolvedDuration note)
          continuing = filter (\(_,untilTick) -> untilTick > start) active
          free = [channel | channel <- [0..15 :: Int],channel /= 9,channel `notElem` map fst continuing]
          pitch = resolvedPitch note + 12 * logBase 2 (tuningReferenceHz (projectTuning project) / 440)
          key = maybe (round pitch) id drumKey
          bend = round (8192 + (pitch - fromIntegral key) / 2 * 8192) :: Int
          velocity = max 1 (round (min 1 (resolvedVelocity note) * 127)) :: Int
      when (end <= start) (Left (problem "midi.notes" "midi-resolution" "960 PPQNより短い音符があります。WAV書出しを使うか長さを伸ばしてください。"))
      when (key < 0 || key > 127) (Left (problem "midi.pitch" "midi-range" "基準周波数を含めた音高がMIDIの範囲を超えます。WAV書出しを使ってください。"))
      channel <- if percussion then Right 9 else case free of
        value:_ -> Right value
        [] -> Left (problem "midi.voices" "midi-channels" "同時に15を超える旋律声があります。音ごとの微分音を保持するにはWAVかステムで書き出してください。")
      let c = fromIntegral channel; k = fromIntegral key
          setup = if percussion then [] else [MidiOut start 1 [0xc0+c,programFor instrument],
            MidiOut start 2 [0xe0+c,fromIntegral (bend .&. 127),fromIntegral ((bend `shiftR` 7) .&. 127)]]
          messages = setup ++ [MidiOut start 3 [0x90+c,k,fromIntegral velocity],MidiOut end 0 [0x80+c,k,0]]
      pure (if percussion then continuing else (channel,end):continuing,events ++ messages)

exportDivision :: Integer
exportDivision = 960

midiTick :: Rational -> Tick
midiTick position = round (position * fromInteger exportDivision)

midiTempos :: Clock.Timeline -> Rational -> Either [DomainError] ([MidiOut], Bool)
midiTempos timeline endBeat = do
  let source = [(b, 60000000 / bpm) | (b,bpm) <- Clock.timelineTempos timeline, b < endBeat]
      byTick = Map.fromList [(midiTick b, micros) | (b,micros) <- source]
      rounded (b, micros) = midiTick b % exportDivision /= b || fromInteger (round micros) /= micros
  events <- traverse encodeTempo (Map.toAscList byTick)
  pure (events, any rounded source)
  where
    encodeTempo (tick, micros) = do
      let value = round micros :: Integer
      when (value < 1 || value > 0xffffff) (Left (problem "midi.tempo" "midi-range" "実効テンポがMIDIの24ビット範囲を超えます。"))
      pure (MidiOut tick (-1) ([0xff, 0x51, 3] ++ bytes24 (fromInteger value)))

programFor :: Instrument -> Word8
programFor instrument = case instrument of
  Bass -> 38; Pad -> 89; Bell -> 10; Lead -> 81; Pluck -> 24; Sample -> 24
  Kick -> 0; Snare -> 0; Hat -> 0; Wobble -> 39; Synth -> 81
  Choir -> 52; Bowed -> 42; Glass -> 98
  Piano -> 0; Fracture -> 38

percussionKey :: Instrument -> Maybe Int
percussionKey instrument = case instrument of
  Kick -> Just 36
  Snare -> Just 38
  Hat -> Just 42
  _ -> Nothing

bytes24 :: Int -> [Word8]
bytes24 value = map (fromIntegral . (.&.255) . shiftR value) [16,8,0]

writeTrack :: Tick -> [MidiOut] -> Put
writeTrack end = writeEvents 0
  where
    writeEvents previous [] = do
      putVariable (fromInteger (end - previous))
      putByteString "\xff\x2f\x00"
    writeEvents previous (MidiOut tick _ bytes:rest) = do
      putVariable (fromInteger (tick - previous))
      mapM_ putWord8 bytes
      writeEvents tick rest

putVariable :: Int -> Put
putVariable value = mapM_ putWord8 (mark (reverse (digits value)))
  where digits n | n < 128 = [fromIntegral n] | otherwise = fromIntegral (n .&.127) : digits (n `shiftR`7)
        mark [] = []; mark [x] = [x]; mark (x:xs) = (x .|.128):mark xs
