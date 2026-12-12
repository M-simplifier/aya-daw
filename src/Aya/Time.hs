{-# LANGUAGE RoleAnnotations #-}

-- | Score events move forward through a change of clock. A question about
-- the sound at some instant travels the other way. Neither loses a sample
-- until the final projection to hardware frames.
--
-- >>> import Control.Category ((>>>))
-- >>> let Right hand = through [(At 1, At (2/3)), (At 2, At 2)]
-- >>> advance (hand >>> inverse hand) (At (7/24)) == At (7/24)
-- True
module Aya.Time
  ( Moment(At), coordinate, Clock, ClockError(..), through, fromRates
  , advance, inverse, rate, changes
  , Signal, signal, sample, pull, linear
  ) where

import Control.Category (Category(..))
import Data.List (scanl')
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Prelude hiding ((.), id)

-- | A coordinate belongs to an axis. There is deliberately no 'Num'
-- instance: adding two timestamps would be adding two origins.
type role Moment nominal
newtype Moment axis = At Rational deriving (Eq, Ord, Show)

coordinate :: Moment axis -> Rational
coordinate (At t) = t

-- | Changes are strictly after the origin. The first slope extends to
-- negative time as well, so a count-in still has a unique inverse.
data ClockError = BadRate !Int | SourceOrder !Int | TargetOrder !Int
  deriving (Eq, Show)

-- One line through a knot, valid up to the next knot. The two directions
-- share a construction, not a numeric root finder.
data Line = Line !Rational !Rational !Rational deriving (Eq, Show)
data Graph = Graph !Line !(Map.Map Rational Line) deriving (Eq, Show)

-- | A continuous, strictly increasing, piecewise affine bijection fixing
-- zero. Adjacent equal slopes coalesce, so equality is extensional.
type role Clock nominal nominal
data Clock a b = Clock !Graph !Graph deriving (Eq, Show)

inverse :: Clock a b -> Clock b a
inverse (Clock f g) = Clock g f

lineAt :: Graph -> Rational -> Line
lineAt (Graph first index) t = maybe first snd (Map.lookupLE t index)

advance :: Clock a b -> Moment a -> Moment b
advance (Clock graph _) (At t) = At (y + (t - x) * slope)
  where Line x y slope = lineAt graph t

-- | Times where the right derivative changes. Zero is the origin, not
-- itself a change.
changes :: Clock a b -> [Moment a]
changes (Clock (Graph _ index) _) = map At (Map.keys index)

-- | Output units per input unit. Right-continuous at the joins.
rate :: Clock a b -> Signal a Rational
rate (Clock graph _) = signal $ \(At t) -> case lineAt graph t of
  Line _ _ slope -> slope

instance Category Clock where
  id = assemble (Line 0 0 1) []
  -- The second clock can change speed between two knots of the first.
  -- Its knots are in b, so first bring them back to a.
  g . f = assemble (at (At 0)) (map at knots)
    where
      knots = Set.toAscList (Set.union (Set.fromDistinctAscList (changes f))
               (Set.fromDistinctAscList (map (advance (inverse f)) (changes g))))
      speed = (*) <$> rate f <*> pull f (rate g)
      at t = Line (coordinate t) (coordinate (advance g (advance f t))) (sample speed t)

-- Only called with successive, consistent lines of positive slope.
assemble :: Line -> [Line] -> Clock a b
assemble origin rows = Clock (graph origin kept) (graph (swap origin) (map swap kept))
  where
    kept = [next | (Line _ _ a, next@(Line _ _ b)) <- zip (origin:rows) rows, a /= b]
    graph start rest = Graph start (Map.fromDistinctAscList [(x,l) | l@(Line x _ _) <- rest])
    swap (Line x y slope) = Line y x (recip slope)

-- | Integrate a tempo plan exactly. The initial slope has index zero,
-- subsequent changes have indices 1, 2, ...
fromRates :: Rational -> [(Moment a, Rational)] -> Either ClockError (Clock a b)
fromRates initial rest
  | initial <= 0 = Left (BadRate 0)
  | otherwise = do
      checkOrder fst SourceOrder rest
      case [i | (i, (_,s)) <- zip [1..] rest, s <= 0] of
        i:_ -> Left (BadRate i)
        [] -> Right (assemble start (drop 1 (scanl' step start rest)))
  where
    start = Line 0 0 initial
    step (Line x y slope) (At t, next) = Line t (y + (t - x) * slope) next

-- | Join strictly increasing pairs of positive times, beginning at (0,0).
-- After the final point the clock continues at unit rate. Include an
-- endpoint on the diagonal to make a local gesture with no lasting offset.
through :: [(Moment a, Moment b)] -> Either ClockError (Clock a b)
through points = do
  checkOrder fst SourceOrder points
  checkOrder snd TargetOrder points
  let origin = (At 0, At 0)
      segment (At x, At y) (At u, At v) = Line x y ((v-y) / (u-x))
      end (At x, At y) = Line x y 1
      linesFrom p [] = [end p]
      linesFrom p (q:qs) = segment p q : linesFrom q qs
  case points of
    [] -> Right (assemble (end origin) [])
    p:ps -> Right (assemble (segment origin p) (linesFrom p ps))

checkOrder :: (p -> Moment t) -> (Int -> ClockError) -> [p] -> Either ClockError ()
checkOrder project bad xs =
  case [i | (i,x,y) <- zip3 [1..] (At 0 : times) times, y <= x] of
    i:_ -> Left (bad i)
    []  -> Right ()
  where times = map project xs

-- | A denotation for values sampled on one axis. This is a pull interface
-- for authoring, not an allocation strategy for the audio thread.
type role Signal nominal representational
newtype Signal t a = Signal (Moment t -> a)

signal :: (Moment t -> a) -> Signal t a
signal = Signal

sample :: Signal t a -> Moment t -> a
sample (Signal f) = f

instance Functor (Signal t) where
  fmap f (Signal g) = Signal (f . g)

instance Applicative (Signal t) where
  pure = Signal . const
  Signal f <*> Signal x = Signal (\t -> f t (x t))

-- | The same question in earlier coordinates.
-- @pull (g . f) s = pull f (pull g s)@.
pull :: Clock a b -> Signal b v -> Signal a v
pull clock (Signal f) = Signal (f . advance clock)

-- | A linear envelope starting at zero time, held outside the given
-- interval. Values need not be monotone. Times must be strictly increasing.
linear :: Rational -> [(Moment t, Rational)] -> Either ClockError (Signal t Rational)
linear initial points = do
  checkOrder fst SourceOrder points
  let index = Map.fromDistinctAscList ((At 0,initial):points)
      value t = case (Map.lookupLE t index, Map.lookupGT t index) of
        (Nothing,_) -> initial
        (Just (_,v),Nothing) -> v
        (Just (At a,v),Just (At b,w)) -> v + (w-v) * ((coordinate t-a)/(b-a))
  pure (signal value)
