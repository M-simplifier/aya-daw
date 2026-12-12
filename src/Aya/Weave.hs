{-# LANGUAGE OverloadedStrings #-}

-- | Several players can share one phrase and disagree on when its notes
-- belong. Each part retimes /occurrences/ within a placement. The original
-- generator, motif and every other placement stay editable.
module Aya.Weave (weave, weaveSchema) where

import Aya.Compile (Compilation, clipSources, compileProject)
import Aya.Conductor (parseTimeRational)
import Aya.Project
import Aya.Time (Clock, Moment(..), Signal, advance, coordinate, inverse, linear, pull, sample, through)
import Control.Category ((>>>))
import qualified Control.Category as Category
import Control.Monad (unless, when)
import Data.Aeson (Key, Object, Value, toJSON, object, withObject, (.:), (.:?), (.!=), (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Parser, parseEither)
import Data.Bifunctor (first)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text

data Local
data Part = Part [Id] Rational (Clock Local Local) (Signal Local Rational)

weaveSchema :: Value
weaveSchema = object
  [ "usage" .= ("weave PROJECT.aya PARTS.json OUT.aya" :: Text)
  , "example" .= object ["parts" .=
      [object ["clips" .= (["left"] :: [Text]), "period" .= (2 :: Int)
              ,"clocks" .= [[[(toJSON (1 :: Int)), ("2/3" :: Value)]]]
              ,"touch" .= [[0,1],[1,0.6],[2,1::Double]]]]]
  , "clocks" .= ("Each clock lists [written,played] interior points. Both axes increase. The origin and end are fixed. Apply clocks left to right. inverse reverses the composite." :: Text)
  , "units" .= ("Local quarter notes from zero, JSON numbers or p/q strings. Each clip length contains whole periods. Select a clip only once." :: Text)
  , "touch" .= ("Optional linear [playedBeat,velocityMultiplier] envelope from 0 to period. Values in 0..1. Repeats with the clock." :: Text)
  , "preserved" .= ("Phrase sources, omitted notes and IDs. Automation and audio stay on their original clocks. No time stretching of recorded sound." :: Text)
  ]

weave :: Project -> Value -> Either [DomainError] (Compilation, Value)
weave project request = do
  base <- compileProject project
  parts <- first (problem "weave" "invalid-clock" . Text.pack) (parseEither parseRequest request)
  let assignments = [(key,part) | part@(Part ids _ _ _) <- parts, key <- ids]
      grouped = Map.fromList assignments
      available = Set.fromList (map clipId (projectClips project))
  when (length assignments /= Map.size grouped) $
    Left (problem "parts.clips" "duplicate-clip" "Select a clip once. Put its clocks in one part.")
  unless (Set.isSubsetOf (Map.keysSet grouped) available) $
    Left (problem "parts.clips" "missing-clip" "A selected clip does not exist in this project.")
  let play (clip,notes) = case Map.lookup (clipId clip) grouped of
        Nothing -> Right (clip,0)
        Just part -> playPart part clip notes
  played <- traverse play (clipSources base)
  compiled <- compileProject project {projectClips=map fst played}
  pure (compiled, object ["clips" .= Map.size grouped, "changedNotes" .= sum (map snd played)])

parseRequest :: Value -> Parser [Part]
parseRequest = fields "weave" ["parts"] $ \o -> do
  ps <- o .: "parts"
  bounded "parts" 64 ps
  traverse parsePart ps

fields :: String -> [Key] -> (Object -> Parser a) -> Value -> Parser a
fields label keys parse = withObject label $ \o ->
  case filter (\key -> notElem key keys) (KeyMap.keys o) of
    [] -> parse o
    key:_ -> fail ("Unknown " ++ label ++ " field " ++ show key)

bounded :: String -> Int -> [a] -> Parser ()
bounded name n xs = when (null xs || not (null (drop n xs))) $
  fail (name ++ " requires 1.." ++ show n ++ " entries")

parsePart :: Value -> Parser Part
parsePart = fields "part" ["clips","period","clocks","inverse","touch"] $ \o -> do
  clips <- o .: "clips"
  bounded "clips" 4096 clips
  period <- o .: "period" >>= parseTimeRational "period"
  unless (period > 0) (fail "period must be positive")
  rows <- o .: "clocks"
  bounded "clocks" 8 rows
  clocks <- traverse (parseClock period) rows
  backwards <- o .:? "inverse" .!= False
  let combined = foldl' (>>>) Category.id clocks
      performed = if backwards then inverse combined else combined
  envelope <- o .:? "touch" >>= maybe (pure (pure 1)) (parseTouch period)
  -- The touch follows the time of the performance. Pulling it back
  -- accents different written notes as the player's clock bends.
  pure (Part clips period performed (pull performed envelope))

parseClock :: Rational -> [[Value]] -> Parser (Clock Local Local)
parseClock period rows = do
  bounded "clock" 128 rows
  points <- traverse parsePair rows
  let end = (At period,At period)
  checked (through ([(At x, At y) | (x,y) <- points] ++ [end]))

parseTouch :: Rational -> [[Value]] -> Parser (Signal Local Rational)
parseTouch period rows = do
  bounded "touch" 256 rows
  points <- traverse parsePair rows
  unless (all (\(_,v) -> v >= 0 && v <= 1) points) (fail "touch multipliers must be in 0..1")
  case points of
    (0,v):rest | (end,_):_ <- reverse rest, end == period ->
      checked (linear v [(At x,y) | (x,y) <- rest])
    _ -> fail "touch must start at zero and end at the period"

checked :: Show e => Either e a -> Parser a
checked = either (fail . ("Invalid clock or touch point: " ++) . show) pure

parsePair :: [Value] -> Parser (Rational,Rational)
parsePair [x,y] = (,) <$> parseTimeRational "coordinate" x <*> parseTimeRational "value" y
parsePair _ = fail "Use pairs, for example [1,\"2/3\"]"

playPart :: Part -> Clip -> [Note] -> Either [DomainError] (Clip,Int)
playPart (Part _ period clock touch) clip notes = do
  let cycles = toRational (clipLength clip) / period
  unless (fromInteger (floor cycles) == cycles) $
    Left (problem ("clips." <> unId (clipId clip)) "incomplete-cycle"
      "Choose a period that divides the clip length exactly.")
  let original = Map.fromList [(noteId n,n) | n <- notes]
      written = Map.fromList [(editKey e,e) | e <- clipEdits clip]
      -- A written edit hides a source occurrence. An insertion has no
      -- source to restore when the inverse clock is applied.
      current = Map.union written (Map.map Override original)
      play (Omit key) = (Just (Omit key),0)
      play (Inserted n) = let n' = move n in (Just (Inserted n'), changed n n')
      play (Override n) =
        let n' = move n
            edit = if Map.lookup (noteId n) original == Just n' then Nothing else Just (Override n')
        in (edit,changed n n')
      changed n n' = if n == n' then 0 else 1
      rendered = map play (Map.elems current)
      edits = [e | (Just e,_) <- rendered]
      count = sum (map snd rendered)
  pure (if count == 0 then clip else clip {clipEdits=edits},count)
  where
    splitTime t = let whole = fromInteger (floor (t / period)) * period
                  in (whole,At (t - whole))
    moveTime t =
      let (whole,local) = splitTime t
      in whole + coordinate (advance clock local)
    move n =
      let start = toRational (noteStart n)
          end = start + toRational (noteDuration n)
          playedStart = moveTime start
          velocity = noteVelocity n * fromRational (sample touch (snd (splitTime start)))
      in n { noteStart=beat playedStart, noteDuration=beat (moveTime end - playedStart)
           , noteVelocity=velocity }
