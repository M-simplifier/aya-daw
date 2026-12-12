{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Aya.Compile
import qualified Aya.Conductor as C
import Aya.Project
import Aya.Time
import Aya.Weave
import Control.Category ((>>>))
import qualified Control.Category as Cat
import Control.Monad (unless)
import Data.Aeson (Value, encode, eitherDecode, object, toJSON, (.=))
import Data.Bifunctor (first)
import Data.Ratio ((%))
import System.Exit (exitFailure)
import Test.QuickCheck hiding (sample, label)

main :: IO ()
main = do
  expect "strict clocks reject stalls, reversals and duplicate coordinates" $
    through [(At 1,At 1),(At 2,At 1)] == Left (TargetOrder 2)
    && through [(At 2,At 1),(At 1,At 2)] == Left (SourceOrder 2)
    && fromRates 1 [(At 2,0)] == Left (BadRate 1)
    && fromRates 0 [] == Left (BadRate 0)
    && fromRates 1 [(At 1,2),(At 1,3)] == Left (SourceOrder 2)
  expect "a knot of the second map may land between the first map's knots" $
    (do f <- fromRates 2 []
        g <- through [(At 1,At 3)]
        pure (changes (f >>> g), sample (rate (f >>> g)) (At (1/2))))
        == Right ([At (1/2)],2)
  expect "split a note at a clock change without changing its end" $
    (do f <- through [(At 1,At (2/3)),(At 2,At 2)]
        let at = coordinate . advance f . At
        pure (at (3/2) - at (1/2), at 1)) == Right (1,2/3)
  either fail putStrLn placement
  check "category, inverse, canonical form, transport, chain rule and pullback" clockLaws
  check "fitting picture after tempo integration, against an independent sum" matchPicture

expect :: String -> Bool -> IO ()
expect name success = putStrLn ((if success then "ok: " else "FAILED: ") ++ name) >> unless success exitFailure

check :: Testable prop => String -> prop -> IO ()
check name prop = do
  putStrLn name
  result <- quickCheckWithResult stdArgs {maxSuccess=750} prop
  unless (isSuccess result) exitFailure

-- Build increasing lists by adding positive integer pairs. Shrinking the
-- inputs never creates a zero span. Points after the last knot matter too.
type Steps = [(Positive Int,Positive Int)]
data Hand
type Path = Clock Hand Hand

path :: Steps -> Either ClockError Path
path xs = through (drop 1 (scanl add (At 0,At 0) (take 6 xs)))
  where
    add (At x,At y) (Positive a,Positive b) = (At (x + fromIntegral a),At (y + fromIntegral b))

clockLaws :: Steps -> Steps -> Steps -> Int -> Property
clockLaws a b c n = case (path a,path b,path c) of
  (Right f,Right g,Right h) ->
    let probes = At (fromIntegral n / 3) : At 0 : changes f ++ changes (f >>> g)
        coincides t =
          let y = advance f t
              fg = f >>> g
              heard = signal (\(At s) -> s*s - 1)
          in conjoin
            [ advance fg t === advance g y
            , advance (inverse f) y === t
            , sample (rate fg) t === sample (rate f) t * sample (rate g) y
            , sample (pull fg heard) t === sample (pull f (pull g heard)) t ]
    in conjoin [(Cat.id >>> f) === f, (f >>> Cat.id) === f
               , ((f >>> g) >>> h) === (f >>> (g >>> h))
               , inverse (f >>> g) === (inverse g >>> inverse f)
               , (f >>> inverse f) === Cat.id, (inverse f >>> f) === Cat.id
               , conjoin (map coincides probes)]
  _ -> counterexample "valid path rejected" False

-- Directly integrate three disjoint strips. Neither composition nor binary
-- search from the implementation is used in the reference.
matchPicture :: Positive Int -> Positive Int -> NonNegative Int -> Property
matchPicture (Positive a) (Positive b) (NonNegative n) =
  let p = 80 + toInteger a `mod` 90
      q = 80 + toInteger b `mod` 90
      t = (toInteger n `mod` 256) % 16
      nominal u = min 3 u / 2 + min 5 (max 0 (u-3)) * (60%p) + max 0 (u-8) * (60%q)
      ref | t <= 6 = nominal t * 3 / nominal 6
          | t <= 12 = 3 + (nominal t - nominal 6) * 3 / (nominal 12 - nominal 6)
          | otherwise = 6 + nominal t - nominal 12
      controls = C.Conductor [C.TempoChange 3 (fromInteger p),C.TempoChange 8 (fromInteger q)]
                   [C.SyncPoint 6 3,C.SyncPoint 12 6] []
  in case C.compileConductor 120 16 controls of
    Left errors -> counterexample (show errors) False
    Right clock -> conjoin [C.beatToSeconds clock t === ref, C.secondsToBeat clock ref === t]

request :: Bool -> Bool -> Value
request undo dynamics = object ["parts" .= [object $
  ["clips" .= [Id "one"],"period" .= (2::Int),"inverse" .= undo,
   "clocks" .= [[[toJSON (1::Int),toJSON ("2/3"::String)]]]] ++
   ["touch" .= [[0,0.5],[2,1::Double]] | dynamics]]]

placement :: Either String String
placement = do
  let motif = Pattern (Id "p") "phrase" 2 [Note (Id "a") 1 1 64 0.75] Nothing []
      at name t = Clip (Id name) (Id "track-1") (Id "p") t 4 0 1
      c = (at "one" 0) {clipEdits=[Omit (Id "a/1"), Inserted (Note (Id "+1") (3/2) 1 67 0.8)]}
      song = emptyProject {projectPatterns=[motif],projectClips=[c,at "two" 4]}
      perform p flags = first show (fst <$> weave p flags)
      notes = resolvedNotes . compiledResolved
  original <- first show (compileProject song)
  played <- perform song (request False False)
  if map (\n -> (resolvedStart n,resolvedDuration n)) (notes played)
       /= [(2/3,4/3),(4/3,1),(5,1),(7,1)]
    then Left ("wrong local clock " ++ show (notes played)) else pure ()
  saved <- eitherDecode (encode (compiledProject played))
  restored <- perform saved (request True False)
  if notes restored /= notes original || projectPatterns saved /= [motif]
    then Left "inverse lost a note or its source" else pure ()
  touched <- perform song (request False True)
  case notes touched of
    x:_ | resolvedVelocity x == 0.5 -> Right "ok: local clocks, cross-period insertion, omission, source and performed touch"
    _ -> Left "touch used written time instead of played time"
