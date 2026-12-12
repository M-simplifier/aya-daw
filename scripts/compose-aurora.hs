{-# LANGUAGE OverloadedStrings #-}
-- AURORA / The Thirteenth Chime. Run from the repository root.
-- All timings are in quarter notes. Only the score boundary rounds the
-- decimal performance offsets. This program never opens an audio device.
module Main (main) where

import Data.Aeson (Key, Value(Array), encode, object, (.=))
import Data.Aeson.Types (Pair)
import qualified Data.ByteString.Lazy as ByteString
import Data.Foldable (toList)
import Data.Char (toLower)
import Data.List (sortOn)
import Data.Text (Text)
import qualified Data.Text as Text
import System.Environment (getArgs)
import System.Exit (die)

type Beat = Rational
type Pitch = Double

data Note = N {onset :: Beat, gate :: Beat, pitch :: Pitch, power :: Double}
type Phrase = [Note]

data Player = Chime | Cantus | Horizon | String | Cello | Glass | Lantern | Keys
            | Swell | Teeth | Sub | Kick | Rim | Air | Dust | Tenor | Spray | Undertone
  deriving (Show, Eq, Enum, Bounded)

data Part = Part Player Text Beat [Beat] Phrase

label :: Player -> Text
label = Text.pack . map toLower . show

after :: Beat -> Phrase -> Phrase
after offset = map (\n -> n{onset = onset n + offset})

shift :: Pitch -> Phrase -> Phrase
shift semitones = map (\n -> n{pitch = pitch n + semitones})

dynamics :: Double -> Phrase -> Phrase
dynamics factor = map (\n -> n{power = factor * power n})

-- The sixteenth before the bar line belongs to the preceding phrase.
bars :: [Phrase] -> Phrase
bars = concat . zipWith after [0,4..]

one :: Player -> Text -> Beat -> Beat -> Phrase -> Part
one who name start beats = Part who name beats [start]

decimal :: Beat -> Double
decimal = fromRational

patternId :: Player -> Text -> Text
patternId Chime "strike" = "strike"
patternId who name = label who <> "-" <> name

patternJSON :: Part -> Value
patternJSON (Part who name beats _ notes) =
  object ["id" .= patternId who name,"name" .= name,"length" .= decimal beats,
          "notes" .= [ (decimal (onset n), decimal (gate n), pitch n, roundLevel (power n))
                     | n <- sortOn onset notes ]]
  where roundLevel x = fromIntegral (round (x * 10000) :: Int) / 10000 :: Double

clipJSON :: Part -> [Value]
clipJSON (Part who name _ offsets _) =
  [object ["track" .= label who,"pattern" .= patternId who name,"at" .= decimal t] | t <- offsets]

lane :: Text -> [(Beat,Double)] -> Value
lane name points = object ["parameter" .= name,"points" .= [(decimal t, x) | (t,x) <- points]]

instrument :: Player -> Text -> Text -> Text -> Double -> Double -> [Pair] -> [Value] -> Value
instrument who name voice color gain pan patch controls =
  object ["id" .= label who,"name" .= name,"instrument" .= voice,"color" .= color,
          "gain" .= gain,"pan" .= pan,"patch" .= object patch,"automation" .= controls]

sound :: Double -> Double -> Int -> Double -> Double -> [Pair]
sound attack decay cutoff tone send =
  ["attack" .= attack,"release" .= decay,"cutoff" .= cutoff,"tone" .= tone,
   "delaySend" .= send,"delayFeedback" .= (0.23 :: Double)]

osc :: Text -> Double -> Double -> Value
osc shape ratio level = object ["shape" .= shape,"ratio" .= ratio,"level" .= level]

-- The sub stays centred as the upper layer closes and reopens its mouth.
subPatch, bitePatch, keysPatch :: Pair
subPatch = "synth" .= object
  ["oscA" .= osc "sine" 1 0.88, "oscB" .= osc "triangle" 2 0.42,
   "modRatio" .= (2 :: Int),"pmIndex" .= (0.09 :: Double),"pmDepth" .= (0 :: Int),
   "formant" .= (0 :: Int),"fold" .= (0 :: Int),"drive" .= (0.64 :: Double),
   "subLevel" .= (0.32 :: Double),"bias" .= (0.12 :: Double)]
bitePatch = "synth" .= object
  ["oscA" .= osc "saw" 1 0.76,"oscB" .= osc "sine" 3 0.53,
   "modRatio" .= (2 :: Int),"pmIndex" .= (0.6 :: Double),"pmDepth" .= (2.8 :: Double),
   "oscBPm" .= (-0.32 :: Double),"formant" .= (0.64 :: Double),"fold" .= (0.8 :: Double),
   "drive" .= (2.6 :: Double),"bias" .= (0.25 :: Double),"motionSkew" .= (0.26 :: Double),
   "subLevel" .= (0 :: Int),"vowel" .= (0.14 :: Double),"vowelDepth" .= (0.63 :: Double)]
keysPatch = "synth" .= object
  ["oscA" .= osc "sine" 1 0.88,"oscB" .= osc "sine" 2.004 0.29,
   "modRatio" .= (1 :: Int),"pmIndex" .= (0.23 :: Double),"pmDepth" .= (0 :: Int),
   "formant" .= (0.21 :: Double),"fold" .= (0 :: Int),"drive" .= (0.18 :: Double),
   "subLevel" .= (0 :: Int)]

orchestra :: [Value]
orchestra =
  [ instrument Chime "The thirteenth chime" "bell" "#F6CA67" 0.86 0
      (sound 0.0018 0.79 11400 0.255 0.14)
      [lane "pan" [(0,0),(6,-0.16),(15,0.18),(24,-0.12),(35,0.13),(45,0),(384,0),(397,-0.16),(403.5,0.15),(410,0)]]
  , instrument Cantus "Aurora" "choir" "#F57C86" 1.17 0
      (sound 0.03 0.125 10900 0.77 0.095 ++ ["synth" .= object ["vowel" .= (0.48 :: Double)]])
      [lane "vowel" vowels,lane "expression" breath]
  , instrument Tenor "Twelve below" "choir" "#D67589" 0.735 (-0.15)
      (sound 0.018 0.107 7600 0.74 0.058) [lane "vowel" vowels,lane "expression" breath]
  , instrument Horizon "Far bank" "choir" "#E5A1DF" 0.46 0.18
      (sound 0.073 0.29 6200 0.5 0.075)
      [lane "vowel" [(0,0.2),(49,0.38),(108,0.53),(160,0.16),(212,0.46),(243,0.34),(266,0.48),(292,0.26),(323,0.43),(370,0.55),(408,0.15)]]
  , instrument String "North wind" "bowed" "#97DBBD" 0.47 (-0.23)
      (sound 0.025 0.13 8000 0.57 0.085) [lane "expression" bow]
  , instrument Cello "Answer" "bowed" "#81B997" 0.51 0.16
      (sound 0.019 0.12 6750 0.48 0.05)
      [lane "expression" [(0,0.43),(47,0.76),(60,0.53),(115,0.61),(118,0.91),(134,0.91),(143,0.6),(161,0.88),(177,0.56),(210,0.82),(290,0.7),(294,0.3),(308,0.42),(320,0.78),(376,0.66),(410,0.28)]]
  , instrument Glass "Sea ice" "glass" "#8FDEEA" 0.41 0.23
      (sound 0.148 0.44 9600 0.59 0.12)
      [lane "expression" [(0,0.18),(4,0.68),(16,0.41),(26,0.73),(38,0.37),(46,0.83),(50,0.13),(80,0.46),(132,0.48),(170,0.65),(198,0.43),(210,0.72),(262,0.24),(287,0.68),(298,0.41),(315,0.61),(360,0.4),(387,0.72),(394,0.38),(403,0.68),(416,0.05)]]
  , instrument Lantern "Lanterns" "pluck" "#80CAD4" 0.64 (-0.43)
      (sound 0.002 0.128 7800 0.48 0.23)
      [lane "pan" [(0,-0.45),(25,0.43),(47,-0.46),(116,-0.38),(130,0.36),(155,-0.32),(172,0.4),(212,-0.32),(300,-0.3),(342,0.36),(382,-0.38),(407,0.19)]]
  , instrument Keys "Ivory" "synth" "#E599A5" 0.275 0.21
      (keysPatch : sound 0.004 0.28 6800 0.53 0.09) []
  , instrument Swell "Undertow" "pad" "#AFA3E2" 0.44 (-0.1)
      (sound 0.044 0.21 2300 0.6 0.06)
      [lane "cutoff" [(0,840),(32,1680),(48,5700),(50,650),(52,5300),(82,3100),(105,7100),(114,1200),(146,950),(180,980),(210,6200),(242,3800),(280,1400),(296,630),(318,3700),(321,6500),(350,4100),(374,8300),(389,1170),(411,690)]]
  , instrument Teeth "Outside teeth" "synth" "#FF866C" 0.51 (-0.08)
      (bitePatch : sound 0.004 0.058 6700 0.64 0.025)
      [lane "wobbleRate" [(0,1),(235,1),(243,2),(255.9,2),(256,4),(259.9,4),(260,1.5),(268,1.5),(269,3),(276,3),(277,1),(283,1),(284,2),(286,2),(291,4),(296,1),(365,2)],
       lane "drive" [(0,0.8),(50,1.2),(112,1.55),(216,1.6),(242,3.6),(259,5),(274,1),(291,6),(310,1.5),(356,2.7),(380,3.2)],
       lane "cutoff" [(0,1800),(48,4800),(60,2900),(98,3600),(115,1200),(210,4200),(242,3300),(244,8700),(251,2500),(258,8500),(264,3700),(274,7900),(278,2500),(289,9200),(294,920),(321,4800),(365,6600),(377,2100)]]
  , instrument Undertone "Undercurrent" "wobble" "#E98791" 0.195 0.13
      ("resonance" .= (0.24::Double) : sound 0.003 0.029 1850 0.52 0.018)
      [lane "wobbleRate" [(0,1),(244,1),(255,3),(262,1.5),(264,3),(275,3),(276,1),(283,1),(288,4),(293,1)]]
  , instrument Sub "Keel" "synth" "#AF8FEE" 0.62 0 (subPatch : sound 0.007 0.051 980 0.28 0) []
  , instrument Kick "Heartbeat" "kick" "#4AAAD9" 0.78 0 (sound 0.001 0.042 10800 0.61 0) []
  , instrument Rim "Breakwater" "snare" "#7CA3E2" 0.98 (-0.04) (sound 0.001 0.049 11200 0.68 0.042) []
  , instrument Air "Silver" "hat" "#6CA9D1" 0.82 0.32 (sound 0.001 0.023 16800 0.27 0.074) []
  , instrument Spray "Salt spray" "snare" "#9CD4FC" 0.42 0.16
      (sound 0.005 0.04 16500 0.93 0.08)
      [lane "pan" [(0,0.11),(42,-0.48),(52,0.58),(53.2,-0.08),(83,-0.61),(84,0.51),(116,0.36),
                   (182,-0.3),(208,0.35),(212,-0.45),(221,0.25),(242,-0.35),(244,0.48),(263,-0.37),
                   (271,0.41),(288,-0.42),(318,0.43),(320,-0.56),(323,0.22),(351,0.51),(352,-0.58),(365,0.28)]]
  , instrument Dust "Dust" "snare" "#76C1F1" 0.64 (-0.42) (sound 0.001 0.095 17600 0.89 0.14)
      [lane "pan" [(0,-0.37),(47,0.43),(54,-0.24),(112,0.4),(167,-0.38),(210,0.48),(239,-0.3),(290,0.49),(318,-0.37),(380,0.39)]]
  ]

-- The chime moves five eighths around the downbeat, visiting all eight
-- positions before the choir comes in. Its thirteenth entrance has no D.
ring, firstLight :: Phrase
ring = [N 0 0.47 66 0.92, N 0.75 0.39 73 0.78]
firstLight = ring ++ [N 1.5 1.68 74 0.99]

chimes :: [Part]
chimes =
  [ Part Chime "strike" 6.5 ([0,6.5..45.5] ++ [384,390.5..403.5]) firstLight
  , one Chime "unfinished" 410 6 ring
  ]

-- Each voicing has its own bass, independent of the spacing of the keys.
data Harmony = H {bass :: Pitch, low :: Pitch, middle :: Pitch, high :: Pitch, crown :: Pitch}

tones :: Harmony -> [Pitch]
tones h = [low h,middle h,high h,crown h]

bm, bmA, g, gm, dFs, em, eGs, a, fs, bb, eb, d, eSus, cs, am, f, c :: Harmony
bm   = H 35 54 57 62 73  -- Bm9
bmA  = H 33 54 59 62 69
g    = H 31 50 59 66 69  -- Gmaj9
gm   = H 31 50 58 64 69
dFs  = H 30 50 57 64 69
em   = H 40 55 59 62 66
eGs  = H 32 52 59 62 66
a    = H 33 52 55 61 71
fs   = H 30 52 58 61 67  -- F#7(b9)
bb   = H 34 53 57 62 64  -- Bbmaj7(#11)
eb   = H 39 55 58 61 69
d    = H 38 54 57 61 64
eSus = H 40 57 59 62 66
cs   = H 37 52 57 64 71
am   = H 33 52 55 60 71
f    = H 41 53 57 60 64
c    = H 36 52 55 59 62

voicing :: Beat -> Beat -> Double -> Harmony -> Phrase
voicing t len vel h =
  [N (t+offset) (len-offset) p (vel*accent) |
     (p,offset,accent) <- zip3 (tones h) [0,0.018,0.031,0.04] [0.86,0.94,0.83,1]]

hit :: Beat -> Double -> Note
hit t = N t 0.24 60

hats :: Beat -> Double -> Note
hats t = N t 0.10 60

opening :: [Part]
opening =
  [ one Glass "black-ice" 0 52 $ bars
    [ [N 1.49 5.7 62 0.78,N 2.95 4.18 69.02 0.56], []
    , [N 0 3.4 66 0.62,N 1.5 5.8 73.04 0.48], [N 0 3.42 64 0.58]
    , [N 0 6.7 59 0.62,N 2.5 5.14 66.02 0.71], []
    , [N 0.5 6.6 69 0.63], [N 1 2.65 71 0.61]
    , [N 0 5.94 70 0.76], [N 0 3.53 64 0.71]
    , [N 0 4.8 66 0.55], [N 0 4.32 76 0.58], [N 0 1.61 79 0.69] ]
  , one Cello "under-ice" 0 52 $ bars
    [ [N 0.12 6.7 47 0.66], [], [N 0 3.2 47 0.67,N 3.5 0.36 50 0.51]
    , [N 0 3.8 45 0.64], [N 0.08 2.8 43 0.82,N 3.25 0.56 42 0.62]
    , [N 0 2.72 40 0.8,N 3 0.72 44 0.68], [N 0 5.74 43 0.82]
    , [N 2 0.71 47 0.72,N 2.75 0.62 50 0.62,N 3.5 0.41 47 0.61]
    , [N 0 3.74 46 0.89], [N 0 1.4 45 0.67,N 1.5 1.4 43 0.75,N 3 0.82 40 0.62]
    , [N 0 2.1 42 0.81,N 2.5 0.9 45 0.67,N 3.5 0.39 50 0.65]
    , [N 0 3.85 52 0.78], [N 0 1.5 46 0.78] ]
  , one Swell "a-shore" 0 52 $ bars
      [if i < 2 then [] else voicing 0 (if i == 12 then 1.58 else 3.47) (0.38+fromIntegral i*0.031) h
      | (i,h) <- zip [0::Int ..] shore]
  , one Keys "cold-keys" 0 52 $ bars
    [case i of
       0 -> voicing 1.54 1.78 0.48 h
       1 -> voicing 0.56 1.16 0.51 h
       8 -> voicing 0 3.32 0.67 h
       12 -> voicing 0 1.46 0.77 h
       _ -> voicing 0 0.62 0.59 h ++ voicing 2.53 0.38 0.43 h
    | (i,h) <- zip [0::Int ..] shore]
  , one Lantern "first-birds" 8 44 $ bars
      [ let H _ x y z w = h
        in if i == 10 then [N 0 0.18 70 0.67,N 0.5 0.22 76 0.81,N 1 0.26 82 0.92]
           else [N 0.5 0.17 x 0.7,N 0.76 0.17 y 0.51,N 1.5 0.21 z 0.81,
                 N 2.255 0.14 y 0.65,N 2.5 0.24 w 0.82,N 3.51 0.25 z 0.67]
      | (i,h) <- zip [0::Int ..] (drop 2 shore)]
  , one Sub "pull" 0 52 $ bars
    [if i == 12 then [N 0.18 1.28 30 0.77]
     else [N 0.18 1.68 (bass h) 0.71] ++ [N 2.23 1.58 (bass h) 0.56 | i >= 4]
    | (i,h) <- zip [0::Int ..] shore]
  , one Kick "compass" 0 52 $
      [N t 0.58 60 (accent t) | t <- [0..49]]
  , one Rim "one-two" 8 44 $
      [hit (t+0.014) (if t < 15 then 0.46 else 0.74) | t <- [1,3..39]]
  , one Air "sleet" 4 48 $
      [hats (t+0.505) (if t < 11 then 0.45 else 0.77) | t <- [0..44]]
  , one Dust "inrush" 32 20 $
      [hit (t+0.034) v | (t,v) <- [(0,0.45),(0.12,0.31),(1,0.35),(3,0.4),(5,0.5),(7,0.56)]]
       ++ [hit t (0.23 + 0.038 * decimal (t-8)) | t <- [8,8.5..13.5] ++ [14,14.25..17.25]]
  , one String "first-answer" 8 44 $ bars
    [ [N 0.5 2.08 57 0.69,N 3 0.69 59 0.5]
    , [N 0 2 62 0.71,N 2.5 1.37 61 0.61]
    , [N 0 2.3 59 0.69,N 2.54 0.38 62 0.53,N 3.5 0.38 64 0.61]
    , [N 0 2.46 66 0.81,N 2.75 0.81 64 0.63]
    , [N 0 1.21 62 0.71,N 1.5 2.73 59 0.77]
    , [N 0.5 0.82 62 0.6,N 1.5 0.89 66 0.78,N 2.5 1.16 69 0.72]
    , [N 0 3.1 70 0.84,N 3.25 0.52 69 0.63]
    , [N 0 2.82 67 0.83,N 3 0.76 64 0.61]
    , [N 0 2.42 66 0.73,N 2.5 0.88 69 0.54,N 3.5 0.41 71 0.57]
    , [N 0 3.19 76 0.81], [N 0 1.5 73 0.89] ]
  ]
  where
    shore = [bm,bm,bm,bmA,em,eGs,g,g,gm,gm,dFs,eSus,fs]
    accent t
      | t == 0 = 0.39
      | t < 8 = 0.23
      | t < 16 = 0.46
      | t < 32 = 0.72
      | otherwise = 0.89


-- The D arrives on the same weak half-beat as the bell's third note.
-- The fourth note puts a different word into the singer's mouth.
call :: Phrase
call = [N 0 0.56 66 0.88,N 0.75 0.55 73 0.78,N 1.5 1.77 74 1,N 3.5 0.37 73 0.75]

refrain, release, ascent :: Phrase
refrain = bars
  [ call
  , [N 0 0.57 71 0.84,N 0.75 0.53 69 0.72,N 1.5 1.4 71 0.94,N 3.5 0.28 69 0.63]
  , [N 0 0.63 66 0.88,N 0.75 0.53 73 0.77,N 1.5 1.37 74 0.98,N 3 0.33 76 0.87,N 3.5 0.36 73 0.81]
  , [N 0 1.52 71 0.89,N 2 0.33 69 0.66,N 2.5 0.8 66 0.71]
  , [N 0 0.51 67 0.79,N 0.75 0.5 71 0.83,N 1.5 1.13 76 0.99,N 3 0.63 74 0.82]
  , [N 0 1.37 73 0.96,N 1.5 0.83 70 0.82,N 2.5 0.82 69 0.71]
  , [N 0 0.61 66 0.73,N 0.75 0.48 69 0.8,N 1.5 1.02 74 0.92,N 2.75 0.56 73 0.8,N 3.5 0.37 71 0.69]
  , [N 0 1.41 70 0.82,N 1.5 1.21 66 0.91] ]

release = bars
  [ call
  , [N 0 0.54 70 0.81,N 0.75 0.5 69 0.79,N 1.5 1.51 70 0.92,N 3.5 0.34 69 0.71]
  , [N 0 0.99 66 0.78,N 1.14 0.29 69 0.68,N 1.5 0.36 71 0.79,N 2 0.37 73 0.8,N 2.5 0.88 74 0.87,N 3.5 2.22 76 1]
  , [N 2 0.37 74 0.78,N 2.5 0.34 73 0.73,N 3 0.77 71 0.85]
  , [N 0 0.64 69 0.76,N 0.75 0.56 71 0.8,N 1.5 1.33 74 0.91,N 3 0.34 76 0.86,N 3.5 0.33 74 0.74]
  , [N 0 1.26 73 0.94,N 1.5 0.63 71 0.78,N 2.25 0.55 69 0.75,N 3 0.69 67 0.8]
  , [N 0 0.55 66 0.87,N 0.75 0.56 73 0.77,N 1.5 2.95 74 0.98]
  , [N 0.75 0.45 73 0.72,N 1.5 0.88 70 0.67] ]

ascent = bars
  [ call
  , [N 0 0.54 70 0.81,N 0.75 0.5 69 0.78,N 1.5 1.42 70 0.94,N 3.5 0.33 69 0.63]
  , [N 0 0.58 66 0.8,N 0.75 0.48 69 0.79,N 1.5 0.31 71 0.83,N 2 0.34 73 0.76,
     N 2.5 0.35 74 0.87,N 3 0.41 76 0.94,N 3.5 2.82 78 1]
  , [N 2.5 0.36 76 0.82,N 3 0.34 74 0.75,N 3.5 0.32 73 0.69]
  , [N 0 1.3 71 0.89,N 1.5 0.61 69 0.82,N 2.25 0.53 67 0.78,N 3 0.76 69 0.84]
  , [N 0 0.56 70 0.81,N 0.75 0.57 69 0.89,N 1.5 1.16 67 0.85,N 3 0.72 64 0.71]
  , [N 0 0.54 66 0.92,N 0.75 0.61 73 0.78,N 1.5 4.52 74 1]
  , [] ]

-- The backing singers enter *after* the exposed note and keep singing
-- through the breath. Long bow strokes take over at the ends of lines.
answer, descant, downstroke :: Phrase
answer = bars
  [ [N 1.58 1.99 59 0.79,N 1.62 1.92 66 0.77]
  , [N 0 1.22 61 0.68,N 1.45 1.76 64 0.77,N 1.53 1.88 67 0.59]
  , [N 1.6 1.32 57 0.71,N 1.66 1.34 66 0.76]
  , [N 0 2.32 62 0.77,N 0.11 2.41 66 0.66,N 2.73 1.32 59 0.7]
  , [N 1.38 1.91 55 0.77,N 1.43 1.87 62 0.8]
  , [N 0 1.31 58 0.8,N 0.07 1.31 67 0.83,N 1.58 1.62 61 0.74]
  , [N 0 1.3 57 0.72,N 1.43 2.31 62 0.78,N 1.5 2.3 66 0.74]
  , [N 0 1.24 61 0.78,N 0.07 1.34 64 0.75,N 1.53 1.25 58 0.72] ]
descant = bars
  [ [N 0 1.59 59 0.74,N 2.63 0.56 62 0.68,N 3.25 0.59 66 0.77]
  , [N 0 1.25 67 0.67,N 1.52 1.14 64 0.83,N 3 0.34 67 0.65,N 3.5 0.34 69 0.71]
  , [N 0 1.61 69 0.88,N 2 1.68 66 0.76]
  , [N 0.11 1.06 62 0.72,N 1.54 0.47 66 0.77,N 2.26 0.38 69 0.81,N 2.72 0.63 71 0.86,N 3.5 0.38 73 0.72]
  , [N 0 1.11 74 0.9,N 1.24 0.53 71 0.82,N 2 1.39 67 0.78]
  , [N 0 1.44 67 0.87,N 1.66 1.63 64 0.72]
  , [N 0 1 62 0.77,N 1.25 0.46 64 0.74,N 1.78 0.55 66 0.71,N 2.5 1.34 69 0.86]
  , [N 0 0.77 67 0.72,N 1 0.35 66 0.67,N 1.5 0.39 64 0.78,N 2 0.84 61 0.78,N 3 0.44 64 0.7] ]
downstroke = bars
  [ [N 0.16 1.18 50 0.81,N 1.61 1.3 55 0.77,N 3 0.72 54 0.68]
  , [N 0.08 2.08 52 0.78,N 2.5 0.56 49 0.69,N 3.25 0.5 45 0.66]
  , [N 0 1.39 42 0.88,N 1.5 1.32 45 0.72,N 3 0.68 50 0.63]
  , [N 0 1.4 47 0.81,N 1.6 1.1 45 0.67,N 3 0.76 43 0.73]
  , [N 0 1.57 40 0.91,N 2 1.72 47 0.75]
  , [N 0 1.51 51 0.83,N 1.76 1.81 46 0.76]
  , [N 0 1.36 50 0.8,N 1.55 1.09 52 0.74,N 3 0.58 54 0.81]
  , [N 0 0.93 52 0.75,N 1.12 0.31 49 0.71,N 1.55 1.12 46 0.82,N 3 0.46 42 0.79] ]

finalAnswer :: Phrase
finalAnswer = bars
  [ [N 1.52 1.96 66 0.87,N 1.57 1.91 59 0.76]
  , [N 0 3.22 62 0.87,N 0.16 3.19 65 0.81]
  , [N 0.1 1.34 57 0.72,N 1.56 1.82 62 0.82,N 3.5 2.51 69 0.82]
  , [N 0 2.02 61 0.69,N 2.27 1.22 64 0.71]
  , [N 0 1.56 59 0.82,N 1.57 1.91 62 0.79]
  , [N 0 1.35 58 0.83,N 1.55 1.63 61 0.69]
  , [N 0.07 3.55 57 0.78,N 1.55 3.85 66 0.84,N 1.57 4.78 62 0.84]
  , [] ]

-- Sing "ah-ee-oh-ah" into the long D. The consonant-like breaks have
-- their own pressure dips, independent of the pitch: a held note can open.
vowels, breath, bow :: [(Beat,Double)]
vowels =
  [(0,0.18)] ++ concatMap (phrase curve) [52,84] ++
  [(180,0.21),(182,0.5),(186,0.82),(190,0.53),(193.5,0.32),(198,0.85),(204,0.49),(209,0.51)] ++
  concatMap (phrase curve) [212,320,352] ++
  [(385,0.29),(409,0.06),(411.5,0.11),(411.93,0.29),(412.44,0.53),(413.41,0.49),(414.92,0.23),(415.8,0.01)]
  where curve = [(0,0.18),(0.31,0.53),(0.61,0.48),(0.79,0.95),(1.21,0.82),(1.47,0.16),
                 (1.81,0.27),(2.28,0.51),(2.92,0.5),(3.28,0.29),(3.61,0.81),(4.24,0.69),
                 (4.88,0.23),(5.46,0.18),(5.93,0.52),(6.8,0.46),(7.4,0.12),
                 (8,0.17),(8.28,0.52),(8.78,0.91),(9.46,0.21),(9.98,0.5),(10.7,0.55),(11.3,0.48),
                 (12,0.51),(13.42,0.33),(14.17,0.84),(14.71,0.36),(15.31,0.09),
                 (16.12,0.64),(16.73,0.92),(17.39,0.26),(18.3,0.5),(19,0.52),(19.88,0.15),
                 (20.47,0.48),(21.33,0.48),(21.7,0.91),(22.55,0.32),(23.64,0.18),
                 (24.13,0.5),(24.82,0.94),(25.54,0.24),(26.12,0.52),(27.4,0.48),
                 (28.25,0.46),(29.64,0.26),(31.5,0.06)]
breath =
  [(0,0.52)] ++ concatMap (phrase curve) [52,84] ++
  [(179,0.4),(183,0.65),(187,0.53),(191,0.74),(196,0.69),(201,0.82),(206,0.91),(208.5,1),(211,0.31)] ++
  concatMap (phrase curve) [212,320,352] ++
  [(386,0.44),(408,0.17),(411.46,0.39),(412.13,0.85),(413.2,0.71),(414.76,0.31),(415.72,0.03)]
  where curve = [(0,0.81),(0.22,0.93),(0.61,0.44),(0.91,0.84),(1.36,0.49),(1.57,0.83),
                 (2.14,1),(3.04,0.87),(3.33,0.46),(3.55,0.76),(4,0.89),(5.58,0.84),
                 (6.2,0.94),(7.32,0.21),(7.78,0.76),(8.09,0.88),(9.5,0.99),(11,0.96),
                 (12.19,0.87),(14.55,0.74),(15.4,0.09),(16.12,0.81),(17.78,1),
                 (19.73,0.88),(21.54,0.84),(23.45,0.53),(24.27,0.85),(25.9,1),
                 (27.34,0.84),(28.5,0.92),(29.61,0.76),(31.56,0.12)]
bow = [(0,0.4),(17,0.78),(25,0.62),(36,0.91),(49,0.84),(52,0.62),(69,0.78),
       (84,0.64),(105,0.8),(113,0.94),(126,0.41),(150,0.8),(177,0.52),(193,0.78),
       (210,0.89),(234,0.78),(268,0.63),(288,0.78),(297,0.27),(306,0.82),(314,0.57),
       (320,0.91),(326,0.72),(348,0.81),(364,0.86),(380,0.93),(391,0.32),(402,0.7),(408,0.23)]

phrase :: [(Beat,Double)] -> Beat -> [(Beat,Double)]
phrase curve start = [(start + t,x) | (t,x) <- curve]


data Take = First | Turn | Last deriving Eq

chorus :: Take -> [Part]
chorus takeNo =
  [ line Sub pulse, line Teeth bite, line Keys piano, line Swell cloth,
    line Lantern glitter, line Kick drum, line Rim backbeat, line Air silver, line Dust clap ]
  where
    (start,section,chords) = case takeNo of
      First -> (52,"fire", [g,a,dFs,bm,em,eb,dFs,fs,g,bb,dFs,cs,g,a,d,fs])
      Turn  -> (212,"mirror", [bm,a,dFs,bm,em,eb,dFs,fs])
      Last  -> (320,"flight",[g,a,dFs,bm,em,eb,dFs,fs,g,bb,dFs,bm,g,gm,d,d])
    line who play = one who section start (4 * fromIntegral count) $
      bars [if cut i || exposed who i then [] else play i h | (i,h) <- zip [0..] chords]
    exposed who i = takeNo == Turn && i < 2 && elem who [Kick,Rim,Dust,Teeth,Swell,Air,Lantern]
    count = length chords
    cut i = i+1 == count && takeNo /= First
    fill i = mod i 8 == 7
    bright i = i > 7 || takeNo == Last
    pulse i h
      | i == 10 = [N 0.18 1.18 p 0.89,N 1.63 1.65 p 0.72]
      | i < 2 && takeNo == Turn = [N 0 3.61 p 0.72]
      | fill i = [N 0.17 1.22 p 0.91,N 1.57 0.29 (p+12) 0.65,N 2.17 0.61 p 0.91]
      | mod i 4 == 1 =
          [N 0.17 0.7 p 0.89,N 1.24 0.55 p 0.66,N 1.82 0.12 (p+12) 0.72,N 2.17 1.02 p 0.9,N 3.47 0.34 (p+7) 0.73]
      | otherwise = [N 0.19 0.62 p 0.91,N 1.17 0.54 p 0.8,N 1.77 0.15 (p+12) 0.57,
                     N 2.19 0.58 p 0.88,N 3.19 0.46 p 0.78,N 3.72 0.16 (p+12) 0.66]
      where p = bass h
    bite i h
      | i == 14 = []
      | takeNo == Last && mod i 4 == 2 = [N 0.3 0.34 p 0.56,N 0.75 0.18 p 0.4,N 1.46 0.4 (p+12) 0.59,N 2.53 0.48 p 0.63]
      | fill i = [N 0.03 0.81 p 0.69,N 1.5 0.18 (p+12) 0.51,N 2 0.79 p 0.67]
      | mod i 4 == 3 = [N 1.76 0.19 p 0.58,N 2.5 0.61 p 0.65,N 3.25 0.46 (p+7) 0.57]
      | bright i = [N 0.4 0.41 p 0.49,N 2.44 0.38 p 0.56]
      | otherwise = [N 2.51 0.37 p 0.55]
      where p = bass h+12
    piano i h
      | i == 10 = voicing 0 1.03 0.58 h ++ voicing 1.5 0.51 0.53 h
      | fill i = voicing 0 0.47 0.61 h ++ voicing 1.5 0.7 0.55 h
      | mod i 4 == 2 = voicing 0.013 0.67 0.62 h ++ voicing 1.52 0.49 0.54 h ++ voicing 3.01 0.34 0.44 h
      | otherwise = voicing 0.01 0.45 0.66 h ++ voicing 1.48 0.36 0.61 h ++ voicing 2.78 0.46 0.43 h
    cloth i h
      | fill i = voicing 0.15 2.45 0.75 h
      | bright i = voicing 0.16 1.5 0.74 h ++ voicing 2.13 1.26 0.78 h
      | otherwise = voicing 0.13 3.58 0.66 h
    glitter i h
      | fill i = [N 0.5 0.24 73 0.62,N 1 0.23 76 0.72,N 1.5 0.19 79 0.76,N 2 0.26 82 0.85]
      | even i = [N 0.51 0.23 (middle h) 0.67,N 1.26 0.22 (high h) 0.55,
                  N 2.5 0.32 (crown h) 0.81,N 3.5 0.29 (high h) 0.76]
      | otherwise = [N 0.5 0.22 (low h+12) 0.71,N 0.76 0.16 (middle h+12) 0.59,N 1.51 0.24 (crown h) 0.65,
                     N 2.26 0.15 (low h+12) 0.48,N 2.5 0.29 (high h+12) 0.71,N 3.54 0.24 (crown h) 0.6]
    drum i _
      | fill i = [N 0 0.61 60 0.98,N 1.48 0.32 60 0.85,N 2 0.51 60 0.97]
      | i == 10 = [N 0 0.64 60 1,N 1.5 0.5 60 0.87,N 3.5 0.37 60 0.98]
      | takeNo == Last && mod i 4 == 1 = [N 0 0.61 60 1,N 0.77 0.28 60 0.7,N 1.5 0.34 60 0.88,N 2 0.63 60 0.96,N 3 0.56 60 0.91]
      | otherwise = [N 0 0.62 60 1,N 1 0.59 60 0.83,N 2 0.62 60 0.97,N 3 0.51 60 0.87]
          ++ [N 3.755 0.19 60 0.61 | mod i 4 == 3]
    backbeat i _
      | fill i = [hit 1.01 0.84,hit 1.76 0.43,hit 2.26 0.55,hit 2.505 0.71,hit 2.754 0.78,hit 3 0.89]
      | i == 10 = [hit 1.52 0.96,hit 2.79 0.46]
      | otherwise = [hit 1.012 0.97,hit 3.014 1] ++ [hit 2.764 0.36 | odd i]
    silver i _
      | i == 10 = []
      | fill i = [hats 0.51 0.83,hats 1.53 0.77,hats 2.26 0.81]
      | otherwise = [hats t v | (t,v) <- [(0,0.47),(0.51,0.94),(1.16,0.45),(1.5,0.89),
                     (2.02,0.57),(2.5,0.99),(3,0.48),(3.51,0.83)]]
                   ++ [hats t v | (t,v) <- [(1.757,0.55),(3.77,0.59)],odd i]
    clap i _
      | mod i 4 == 0 = [hit 0.006 0.8,hit 0.116 0.42,hit 0.19 0.26,hit 1.058 0.8,hit 3.052 0.87]
      | i == 10 = [hit 1.56 0.92]
      | fill i = [hit 1.065 0.74,hit 2.537 0.7,hit 3.041 0.91]
      | otherwise = [hit 1.061 0.8,hit 1.102 0.32,hit 3.057 0.88]


tide, risingBass :: Phrase
tide = bars
  [ [N 0.05 1.37 62 0.82,N 1.5 1.3 66 0.69,N 3 0.78 69 0.75]
  , [N 0 1.38 65 0.84,N 1.54 1.46 64 0.73,N 3.1 0.62 62 0.7]
  , [N 0 1.22 57 0.7,N 1.48 1.27 62 0.79,N 3 0.37 64 0.77,N 3.5 1.91 66 0.91]
  , [N 1.5 0.69 64 0.79,N 2.23 0.91 61 0.72,N 3.5 0.37 64 0.67]
  , [N 0 1.29 62 0.82,N 1.55 1.27 59 0.73,N 3 0.76 62 0.72]
  , [N 0 1.28 64 0.82,N 1.53 1.26 67 0.77,N 3 0.8 69 0.77]
  , [N 0 0.41 69 0.71,N 0.51 0.41 71 0.75,N 1 0.38 73 0.81,N 1.55 1.22 74 0.83,N 3 1.15 76 0.79]
  , [N 0.5 0.53 73 0.72,N 1.22 0.41 69 0.68,N 1.76 0.78 66 0.71] ]
risingBass = bars
  [ [N 0 2.81 43 0.77,N 3 0.79 45 0.69]
  , [N 0 2.72 46 0.86,N 3 0.68 50 0.67]
  , [N 0 1.33 54 0.82,N 1.58 1.28 50 0.79,N 3 0.8 45 0.68]
  , [N 0 1.63 49 0.77,N 2 1.19 52 0.76,N 3.5 0.37 54 0.69]
  , [N 0 1.68 55 0.86,N 2 1.38 50 0.73]
  , [N 0 1.24 52 0.78,N 1.61 1.63 55 0.79]
  , [N 0 2.65 54 0.86,N 3 0.84 52 0.74], [N 0 2.53 50 0.81] ]

choruses :: [Part]
choruses =
  [ Part Cantus "aurora" 32 starts refrain
  , Part Horizon "bank" 32 starts answer
  , Part String "response" 32 starts descant
  , Part Cello "under-song" 32 starts downstroke
  , one Cantus "long-way" 84 32 release
  , one String "tide" 84 32 tide
  , one Cello "tide" 84 32 (dynamics 0.82 risingBass)
  , one Glass "inside" 212 32 $ bars [[N 1.52 2.09 (high h+12) 0.61] | h <- [bm,a,dFs,bm,em,eb,dFs,fs]]
  , one Cantus "sky" 352 32 ascent
  , one String "sky" 352 32 (dynamics 1.06 tide)
  , one Cello "sky" 352 32 risingBass
  , one Horizon "sky" 352 32 finalAnswer
  ] ++ concatMap chorus [First,Turn,Last]
  where starts = [52,212,320]


-- The cello waits an extra sixteenth before the same upward fifth.
-- The pluck answers once. Later it anticipates the cello instead.
verse :: [Part]
verse =
  [ one Cello "my-turn" 116 64 $ bars
    [ [N 0.25 0.41 47 0.9,N 0.99 0.51 54 0.82,N 1.75 0.98 55 0.96,N 3 0.41 54 0.77,N 3.5 0.4 50 0.75]
    , [N 0 1.57 52 0.88,N 2.56 0.33 55 0.76,N 3 0.51 59 0.83]
    , [N 0.25 0.37 57 0.9,N 1 0.29 56 0.7,N 1.5 0.44 57 0.84,N 2.25 0.64 61 0.92,N 3.5 0.45 59 0.74]
    , [N 0 2.81 57 0.89]
    , [N 0.5 0.47 52 0.81,N 1.25 0.41 55 0.78,N 2 0.54 59 0.87,N 2.7 0.18 60 0.71,N 3 0.68 62 0.88]
    , [N 0.07 1.31 59 0.83,N 1.51 0.57 55 0.72,N 2.5 1.28 54 0.87]
    , [N 0.04 0.49 53 0.81,N 0.76 0.51 57 0.78,N 1.54 0.87 58 0.91,N 2.58 0.38 57 0.72,N 3.1 0.51 53 0.75]
    , [N 0 1.23 52 0.86,N 1.57 0.51 49 0.77,N 2.26 0.71 46 0.88]
    , [N 0.28 0.36 47 0.91,N 1 0.37 54 0.83,N 1.78 1.01 55 0.94,N 3 0.42 54 0.72,N 3.52 0.32 50 0.74]
    , [N 0.04 1.57 55 0.86,N 2.29 0.82 59 0.88,N 3.5 0.29 62 0.73]
    , [N 0.02 0.88 64 0.91,N 1 0.53 61 0.79,N 1.76 0.52 57 0.77,N 2.5 1.06 61 0.84]
    , [N 0 1.16 59 0.91,N 1.57 0.83 56 0.74,N 2.5 1.16 52 0.86]
    , [N 0.29 0.46 48 0.88,N 1.01 0.55 55 0.85,N 1.76 1.04 59 0.89,N 3 0.87 62 0.9]
    , [N 0.08 1.12 60 0.9,N 1.5 0.87 58 0.88,N 2.51 0.61 57 0.78,N 3.25 0.57 55 0.81]
    , [N 0.08 2.18 54 0.83,N 2.77 0.82 50 0.77]
    , [N 0.14 1.31 49 0.87,N 1.56 0.56 52 0.76,N 2.28 1.21 54 0.91] ]
  , one String "watching" 116 64 $ bars
    [ [], [], [], [N 0.53 0.71 69 0.51,N 1.56 1.39 66 0.67,N 3.06 0.81 64 0.72]
    , [N 0.29 2.74 67 0.67], [N 0 1.34 66 0.65,N 1.51 1.39 62 0.71]
    , [N 0.11 1.48 64 0.69,N 1.75 1.57 65 0.73], [N 0 3.13 64 0.68]
    , [N 0 1.08 62 0.67,N 1.61 1.69 66 0.78], [N 0.29 3.21 67 0.73]
    , [N 0 1.39 69 0.75,N 1.54 0.61 71 0.68,N 2.42 1.27 73 0.76]
    , [N 0 1.37 71 0.75,N 1.92 0.54 68 0.7,N 2.75 0.88 64 0.74]
    , [N 0.08 1.31 67 0.68,N 1.62 1.79 71 0.73]
    , [N 0 1.44 70 0.72,N 1.75 0.87 69 0.71,N 3 0.82 67 0.73]
    , [N 0 1.4 69 0.69,N 1.5 1.65 66 0.77], [N 0 1.56 64 0.69,N 2 1.47 61 0.76] ]
  , one Horizon "across" 132 48 $ bars
    [ [N 0 2.94 55 0.61], [N 1.24 1.87 59 0.67], [N 0.24 3.37 58 0.71], [N 0 2.4 52 0.64]
    , [], [], [], [N 0 3.33 56 0.69], [N 0.5 2.82 55 0.74], [N 0.12 3.6 58 0.73]
    , [N 0 2.56 57 0.67], [N 0 2.22 58 0.77] ]
  , one Glass "reflections" 116 64 $ bars
      [ [N 0.6 2.76 (middle h + 12.04) 0.54 | odd i] ++
        [N 1.5 1.79 (high h + 12) 0.41 | mod i 4 == 3] | (i,h) <- changes ]
  , one Keys "after-you" 116 64 $ bars
      [ [N 0.03 0.48 (bass h+12) 0.59] ++
        voicing (if even i then 1.48 else 0.54) 0.74 0.58 h ++
        voicing (if even i then 3.06 else 2.73) 0.47 0.43 h | (i,h) <- changes ]
  , one Lantern "ahead" 116 64 $ bars
      [ if even i then
          [N 1.77 0.19 (high h) 0.68,N 2.52 0.27 (middle h+12) 0.76,
           N 3.26 0.24 (high h+12) 0.85,N 3.77 0.17 (middle h+12) 0.66]
        else [N 0.27 0.13 (middle h) 0.62,N 0.53 0.17 (high h) 0.71,
              N 0.79 0.21 (crown h) 0.83,N 2.2 0.14 (low h+12) 0.55,N 2.54 0.32 (high h) 0.75]
        | (i,h) <- changes ]
  , one Sub "night-bus" 116 64 $ bars
      [ [N 0.13 1.23 (bass h) 0.83,N 2.25 0.51 (bass h+12) 0.55]
        ++ [N 3.12 0.63 (bass h) 0.73 | i>=4] | (i,h) <- changes ]
  , one Kick "skip" 116 64 $ bars
      [ [N 0 0.54 60 0.87] ++ [N 1.76 0.52 60 0.74 | even i] ++
        [N 2.94 0.49 60 0.79 | i>=4] ++ [N 3.56 0.28 60 0.62 | mod i 4 == 3] | (i,_) <- changes ]
  , one Rim "lazy" 116 64 $ bars
      [ [hit 2.035 0.83] ++ [hit 1.31 0.29 | even i] ++ [hit 3.76 0.34 | i>=8] | (i,_) <- changes ]
  , one Dust "brush" 116 64 $ bars
      [ [hit 2.072 0.66,hit 2.17 0.29] ++ [hit 3.25 0.34 | mod i 4 == 3] | (i,_) <- changes ]
  , one Air "lilt" 116 64 $ bars
      [ [hats 0.52 0.73,hats 1.28 0.56,hats 1.56 0.79,hats 2.55 0.68,hats 3.49 0.77] ++
        [hats t 0.51 | t <- [3.67,3.84],odd i] | (i,_) <- changes ]
  ]
  where changes = zip [0::Int ..] [bm,em,a,dFs,c,g,bb,fs,bm,g,cs,eGs,c,gm,dFs,fs]


ramp :: [Part]
ramp =
  [ one Cantus "before" 180 32 $ bars
    [ [N 0.52 0.46 62 0.65,N 1.25 0.47 62 0.72,N 2 1.38 67 0.82]
    , [N 0 1.34 69 0.79,N 1.5 0.56 67 0.77,N 2.26 0.97 64 0.71]
    , [N 0.5 0.44 65 0.77,N 1.25 0.45 65 0.8,N 2 1.62 69 0.85]
    , [N 0 1.37 72 0.87,N 1.53 0.86 69 0.75,N 2.7 0.92 67 0.69]
    , [N 0 0.87 66 0.76,N 1 0.83 67 0.78,N 2 1.73 71 0.88]
    , [N 0 1.41 70 0.82,N 1.5 0.87 69 0.8,N 2.5 0.76 67 0.78,N 3.47 1.8 69 0.91]
    , [N 1.51 0.55 71 0.84,N 2.26 0.58 73 0.91,N 3 0.78 74 0.94]
    , [N 0 1.09 76 0.98,N 1.5 0.44 73 0.76] ]
  , one String "running" 180 32 $ bars
      [ let H _ x y z w = h in
        [N t 0.33 key v | (t,key,v) <- zip3 [0,0.5..3.5] [x,y,z,w,z,w,z,y]
            [0.69,0.57,0.68,0.78,0.68,0.72,0.68,0.57], i<7 || t<2] | (i,h) <- changes]
  , one Cello "coming-up" 180 32 $ bars
      [ [N 0 1.92 (bass h+12) (0.74+0.02*fromIntegral i)]
        ++ [N 2.06 1.46 (bass h+19) 0.63 | i<7] | (i,h) <- changes ]
  , one Glass "ribbon" 180 32 $ bars
      [ [N 0.66 2.99 (middle h+12.03) 0.56 | i<7] | (i,h) <- changes ]
  , one Swell "billow" 180 32 $ bars
      [ voicing 0.11 (if i<7 then 3.47 else 1.61) (0.48+0.052*fromIntegral i) h | (i,h) <- changes ]
  , one Sub "deep" 180 32 $ bars
      [ [N 0.18 1.52 (bass h) 0.81] ++ [N 2.22 1.48 (bass h) 0.76 | i<7] | (i,h) <- changes ]
  , one Kick "closer" 180 32 $ [N t 0.48 60 0.9 | t <- [0,2..14] ++ [16..29]]
  , one Rim "faster" 180 32 $
      [hit (t+0.018) (0.5+0.013*decimal t) | t <- [2,6..14] ++ [17,19..23] ++ [24,24.5..27.5] ++ [28,28.25..29.75]]
  , one Air "above" 180 32 $ [hats t (0.36+0.017*decimal t) | t <- [0.5,1.5..29.5]]
  , one Dust "updraft" 204 8 $ [hit t (0.28+0.076*decimal t) | t <- [0.027,0.527..5.92]]
  ]
  where changes = zip [0::Int ..] [em,am,f,c,g,gm,a,fs]

-- Turn the three notes upside down in the bass. Each question consumes
-- thirteen eighths even when its answer is a shower of triplets.
waves :: [(Beat,Int,Pitch)]
waves = zip3 [0,6.5..] [0..] [30,35,31,33,30,35,34,30]

breakers :: [Part]
breakers =
  [ one Teeth "reverse-tower" 244 52 $ concat
      [ after t (growl i root) | (t,i,root) <- waves ]
  , one Sub "heavy-water" 244 52 $ concat
      [ after t $ [N 0.15 0.47 (root+8) 0.81,N 0.84 0.46 (root+7) 0.76,N 1.62 1.27 root 0.92]
           ++ (if i<7 then [N 3.24 0.56 root 0.77,N 4.61 1.21 root 0.84] else [])
        | (t,i,root) <- waves ]
  , one Cello "bristle" 244 52 $ concat
      [ after t $ [N 0.027 0.41 (root+20) 0.83,N 0.78 0.37 (root+19) 0.73,N 1.54 0.78 (root+12) 0.84]
        | (t,_,root) <- waves ]
  , one Glass "needles" 244 52 $ concat
      [ after t [N 1.45 2.47 (root+43.03) 0.62] | (t,i,root) <- waves,i<7 ]
  , one Lantern "thrown" 244 52 $ concat
      [ after t [N 3.01 0.17 (root+36) 0.89,N 3.76 0.21 (root+43) 0.77,N 4.51 0.49 (root+44) 0.96]
        | (t,i,root) <- waves, i<7 ]
  , one Horizon "shouts" 244 52 $ concat
      [ after t [N 0 0.34 (root+24) 0.9,N 0.78 0.34 (root+31) 0.88,
                 N 1.53 1.04 (root+32) 0.97,N 1.59 0.94 (root+24) 0.87]
        | (t,i,root) <- waves,even i ]
  , one String "white-line" 244 52 $ concat
      [ after t [N 1.57 1.33 (root+31) 0.73,N 3.06 0.67 (root+32) 0.76,
                 N 3.81 0.56 (root+31) 0.74,N 4.5 1.33 (root+24) 0.82]
        | (t,i,root) <- waves, i>=3,i<7 ]
  , one Kick "big-steps" 244 52 $ bars
      [ [N 0 0.61 60 1] ++ [N 0.76 0.44 60 0.83 | mod i 3 == 0] ++
        [N 1.49 0.39 60 0.92 | i<12] ++ [N 2.78 0.47 60 0.84 | odd i] ++
        [N 3.49 0.42 60 0.74 | mod i 4 == 3] | i <- [0..12::Int] ]
  , one Rim "towers" 244 52 $ bars
      [ [hit 2.016 1,hit 2.082 0.53] ++ [hit 1.794 0.32 | even i] ++
        [hit 3.284 0.52 | mod i 3 == 2] | i <- [0..11::Int] ]
  , one Dust "wake" 244 52 $ bars
      [ [hit 2.051 0.99,hit 2.151 0.52] ++ [hit t 0.58 | t <- [0.02,0.17,0.33],even i] | i <- [0..11::Int] ]
  , one Air "wire" 244 52 $ bars
      [ [hats 0.5 0.91,hats 1.02 0.59,hats 1.52 0.89,hats 2.51 0.96]
        ++ if even i then [hats 3.51 0.84] else [hats 3 0.73,hats 3.167 0.6,hats 3.334 0.52,hats 3.5 0.84,hats 3.667 0.67,hats 3.834 0.55]
      | i <- [0..11::Int] ]
  ]
  where
    growl i root =
      let statement = [N 0 0.52 20 0.89,N 0.75 0.53 19 0.82,N 1.5 1.21 12 0.98]
          reply
            | i == 7 = [N 3 0.43 12 0.91]
            | i == 3 = [N t 0.24 p 0.83 | (t,p) <- zip [3,3+1/3..] [12,12,19,20,19,12,24,19,12]]
            | even i = [N 3 0.69 12 0.81,N 3.77 0.31 24 0.68,N 4.5 0.68 12 0.94,N 5.48 0.43 19 0.82]
            | otherwise = [N 3.19 0.18 12 0.81,N 3.5 0.26 12 0.89,N 4.25 1.24 24 0.87,N 5.76 0.4 12 0.75]
      in shift root (statement ++ reply)


-- The crash cuts to a waltz. Six bars of four fit eight strokes of three.
bridge :: [Part]
bridge =
  [ one Keys "no-clock" 296 24 $ groups (\h -> voicing 0.12 1.79 0.63 h)
  , one Lantern "waltz" 296 24 $ groups $ \h ->
      [N 0.03 0.58 (low h) 0.74,N 1 0.29 (high h) 0.66,N 2 0.39 (crown h) 0.72]
  , one Cello "slower" 296 24 $ groups (\h -> [N 0.03 2.54 (bass h+12) 0.59])
  , one String "closer" 296 24
      [N 0.11 1.87 54 0.67,N 2.04 0.72 61 0.62,N 3.05 2.37 62 0.74,N 5.56 0.35 64 0.59,
       N 6 1.98 65 0.77,N 8.02 0.71 69 0.72,N 9 2.47 67 0.81,N 11.57 0.34 65 0.68,
       N 12.08 1.71 64 0.78,N 14.06 0.78 67 0.7,N 15.01 2.53 70 0.86,
       N 18.04 0.84 69 0.78,N 19 0.75 71 0.81,N 20 0.72 73 0.84,N 21 1.27 76 0.89]
  , one Glass "aureole" 296 24
      [N 0.04 4.71 69.06 0.62,N 3 4.81 74 0.56,N 6 4.62 77.04 0.67,N 9 4.89 76 0.61,
       N 12 4.89 79.03 0.74,N 15 4.78 76 0.73,N 18 4.08 73 0.71]
  , one Horizon "open" 296 24
      [N 3 2.91 50 0.67,N 6 2.89 53 0.71,N 9 2.81 52 0.78,N 12 5.49 55 0.81,
       N 15 2.6 58 0.73,N 18 4.34 57 0.89,N 18.24 4.21 64 0.84]
  , one Kick "again" 308 12 $ [N t 0.52 60 (0.57+decimal t*0.043) | t <- [0,3,6,8,9]]
  , one Dust "in-breath" 312 8 $ [hit t (0.21+decimal t*0.076) | t <- [0,0.5..3.5] ++ [4,4.25..6.25]]
  ]
  where groups play = concat $ zipWith after [0,3..] $ map play [bm,g,bb,f,c,gm,a,fs]

-- The bell falls silent one note early. Let the singer take its place.
coda :: [Part]
coda =
  [ one Cello "last-ferry" 384 32 $
      [N 0.1 4.8 47 0.7,N 5 1.14 45 0.59,N 6.53 5.58 43 0.71,
       N 13 4.73 40 0.69,N 18.05 1.21 44 0.61,N 19.51 3.83 45 0.69,N 23.6 1.12 49 0.56,
       N 27.5 3.12 50 0.58]
  , one Glass "afterimage" 384 32 $
      [N 0.03 6.08 66.02 0.63,N 1.54 4.3 74 0.57,N 6.5 5.8 71 0.53,
       N 8.04 4.21 74 0.54,N 13.03 5.9 68.02 0.55,N 14.5 4.11 74 0.54,
       N 19.54 4.83 67 0.49,N 21 3.91 74 0.45,N 27.58 3.27 69.02 0.36]
  , one Keys "harbour" 384 32 $
      concat [after t (voicing 0.04 1.68 v h) | (t,h,v) <- [(0,bm,0.57),(6.5,g,0.49),(13,eGs,0.46),(19.5,a,0.43),(27.52,d,0.43)]]
  , one String "go-home" 384 32
      [N 2.96 1.02 61 0.63,N 4.07 1.6 59 0.71,N 9.47 1.04 59 0.6,N 10.53 1.44 57 0.64,
       N 15.97 1.03 59 0.63,N 17.06 1.63 56 0.64,N 22.52 0.92 57 0.59,N 23.62 1.48 61 0.63]
  , one Sub "shore" 384 32
      [N 0 3.31 35 0.56,N 6.5 3.04 31 0.52,N 13 2.82 32 0.49,N 19.5 2.57 33 0.47,N 27.5 2.83 38 0.45]
  , one Cantus "thirteen" 410 6 [N 1.5 4.1 74 0.91]
  ]



-- Release the singer's lower octave early enough for the breath to be
-- heard. The growl reinforces the falling intervals with a different articulation.
colour :: [Part]
colour =
  [ one Tenor "first-reply" 52 32 $ lower [0,1,2,4,6] refrain
  , one Tenor "return" 84 32 $ lower [0,1,2,3,6] release
  , one Tenor "mirror" 212 32 $ lower [0..7] refrain
  , one Tenor "flight" 320 32 $ lower [0..7] refrain
  , one Tenor "top" 352 32 $ lower [0..7] ascent
  , one Tenor "last-word" 410 6 [N 1.55 3.17 62 0.71]
  , one Undertone "falling" 244 52 $ concat
      [ after t (shift root $ [N 0.01 0.63 8 0.92,N 0.76 0.61 7 0.84,N 1.53 1.27 0 0.99] ++
          [N 3.03 0.89 0 0.66 | i < 7] ++ [N 4.38 1.2 12 0.81 | odd i,i<7])
      | (t,i,root) <- waves ]
  , Part Spray "breaking" 2 [52,84,116,180,220,244,270,320,352,363.5] $
      [N (decimalBeat j) 0.12 60 (0.79 / (1 + 0.112 * fromIntegral j))
      | j <- [0..21::Int]]
  , Part Spray "rising" 3 [46.5,77,108.5,207,238.5,286,315.5,345.5] $
      [N (fromIntegral j*0.063) 0.085 60 (0.025 + 0.75 * (fromIntegral j / 45)^ (2::Int))
      | j <- [0..45::Int]]
  ]
  where
    lower :: [Int] -> Phrase -> Phrase
    lower selected notes =
      [ n{pitch=pitch n-12.03, onset=onset n + 0.024, gate=gate n*0.93, power=power n*0.93}
      | n <- notes, elem (floor (onset n / 4)) selected ]
    decimalBeat j = fromIntegral j*0.068 + fromIntegral (mod (7*j) 5)*0.004

-- The short room is shared, so even the isolated triplets carry the
-- physical space of the chime. The longer return has no bass instruments.
fx :: Text -> [(Key,Double)] -> Value
fx kind values = object ("type" .= kind : [key .= value | (key,value) <- values])

highpass :: Double -> Value
highpass hz = fx "highpass" [("hz",hz)]

scoop :: Double -> Double -> Double -> Value
scoop hz q gain = fx "eq" [("hz",hz),("q",q),("gainDb",gain)]

strip :: Player -> Text -> Double -> Double -> [Value] -> Value
strip player output room sky inserts = object
  [ "id" .= label player, "output" .= output, "inserts" .= inserts
  , "sends" .= [object ["to" .= (target::Text), "gain" .= amount] |
        (target,amount) <- [("room",room),("vault",sky)], amount > 0] ]

bus :: Text -> [Value] -> Value
bus name inserts = object ["id" .= name,"inserts" .= inserts]

mixer :: Value
mixer = object
  [ "tracks" .=
      [ strip Chime "master" 0.21 0.36 [highpass 190,scoop 2550 1.2 (-1.8)]
      , strip Cantus "master" 0.21 0.41
         [highpass 165, scoop 1800 0.82 1.9,
          fx "compressor" [("thresholdDb",-19),("ratio",2.6),("attackMs",12),("releaseMs",91),("makeupDb",1.9)]]
      , strip Tenor "master" 0.18 0.38 [highpass 96,scoop 320 1.05 (-2.5),scoop 2400 0.76 1.9]
      , strip Spray "kit" 0.49 0.23 [highpass 5800]
      , strip Undertone "master" 0.1 0 [highpass 105,scoop 1030 0.95 (-2.7)]
      , strip Horizon "strings" 0.12 0.34 [highpass 126]
      , strip String "strings" 0.19 0.27 [highpass 147,scoop 1870 0.88 (-1.4)]
      , strip Cello "strings" 0.16 0.2 [highpass 63,scoop 272 0.85 (-1.7)]
      , strip Glass "strings" 0 0.49 [highpass 140]
      , strip Lantern "keys-bus" 0.24 0.28 [highpass 138]
      , strip Keys "keys-bus" 0.21 0.13 [highpass 117]
      , strip Swell "keys-bus" 0 0.13 [highpass 172]
      , strip Teeth "master" 0.13 0 [highpass 97, scoop 741 1.3 (-1.8)]
      , strip Sub "master" 0 0
          [object ["type" .= ("compressor"::Text),"key" .= label Kick,"thresholdDb" .= (-23::Int),
            "ratio" .= (4::Int),"attackMs" .= (2::Int),"releaseMs" .= (84::Int)]]
      , strip Kick "master" 0 0 [highpass 26,scoop 135 0.81 (-1.5)]
      , strip Rim "kit" 0.33 0.045 [highpass 125]
      , strip Air "kit" 0.18 0 [highpass 3700]
      , strip Dust "kit" 0.39 0.14 [highpass 740] ]
  , "buses" .=
      [ bus "strings" [yieldToVoice 850 4.2]
      , bus "keys-bus" [yieldToVoice 1060 4.7, scoop 330 0.78 (-1.4)]
      , bus "kit" [fx "compressor" [("thresholdDb",-19),("ratio",3),("attackMs",11),("releaseMs",73),("makeupDb",1.1)]]
      , bus "room" [highpass 230,
          fx "reverb" [("size",0.66),("decay",0.82),("damping",0.52),("preDelayMs",7),("mix",1)]]
      , bus "vault" [highpass 260,
          fx "reverb" [("size",1.43),("decay",2.68),("damping",0.39),("preDelayMs",36),("mix",1)]] ]
  , "master" .=
      [fx "highShelf" [("hz",7100),("gainDb",1.35)],
       fx "compressor" [("thresholdDb",-12),("ratio",2),("attackMs",21),("releaseMs",103),("makeupDb",2.1)],
       fx "limiter" [("ceilingDb",-1.35),("releaseMs",71)]] ]
  where yieldToVoice hz depth =
          object ["type" .= ("dynamicEq"::Text),"key" .= label Cantus,"hz" .= (hz::Int),
                  "q" .= (0.76::Double),"thresholdDb" .= (-34::Int),"depthDb" .= (depth::Double),
                  "attackMs" .= (3::Int),"releaseMs" .= (124::Int)]

conductor :: Value
conductor = object
  [ "tempos" .= [object ["beat" .= (t::Int),"bpm" .= (bpm::Int)] | (t,bpm) <- [(296,120),(304,144),(316,150)]]
  , "markers" .= [object ["name" .= (name::Text),"beat" .= (t::Double)] |
       (t,name) <- [(0,"I / Across four"),(52,"II / Aurora"),(116,"III / Ferryman"),
                    (180,"IV / The climb"),(212,"V / Mirrored"),(244,"VI / The tower falls"),
                    (296,"VII / Slow waltz"),(320,"VIII / Open sky"),(384,"IX / Return"),
                    (410,"The thirteenth chime"),(411.5,"A voice for the missing D")]] ]


parts :: [Part]
parts = chimes ++ opening ++ choruses ++ verse ++ ramp ++ breakers ++ bridge ++ coda ++ colour

-- Keep one line per instrument, pattern or clip in the generated JSON.
score :: ByteString.ByteString
score = "{\n  " <> ByteString.intercalate ",\n  " (map field fields) <> "\n}\n"
  where
    field (key,value) = encode key <> ": " <> section value
    section (Array xs) = "[\n    " <> ByteString.intercalate ",\n    " (map encode (toList xs)) <> "\n  ]"
    section value = encode value
    fields :: [Pair]
    fields =
      [ "version" .= (1::Int),"id" .= ("aurora"::Text),"title" .= ("AURORA / The Thirteenth Chime"::Text)
      , "tempo" .= (150::Int),"beatsPerBar" .= (4::Int),"bars" .= (104::Int),"masterGain" .= (1::Int)
      , "conductor" .= conductor,"mixer" .= mixer,"tracks" .= orchestra
      , "patterns" .= map patternJSON parts,"clips" .= concatMap clipJSON parts ]

main :: IO ()
main = do
  args <- getArgs
  case args of
    [file] -> ByteString.writeFile file score
    _ -> die "usage: runghc scripts/compose-aurora.hs OUTPUT.score.json"
