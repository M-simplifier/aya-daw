module Aya.Audio.Oscillator (sineSize, sineSample, sineUnit, wrapPhase, advancePhase, polyBlep) where

import Foreign (Ptr, peekElemOff)

sineSize :: Int
sineSize = 8192

sineSample :: Ptr Double -> Double -> IO Double
sineSample table phase = sineUnit table (wrapPhase phase)
{-# INLINE sineSample #-}

-- For phases already reduced to [0,1). The table has a guard sample at 1.
sineUnit :: Ptr Double -> Double -> IO Double
sineUnit table phase = do
  let position = phase*fromIntegral sineSize
      index = min (sineSize-1) (truncate position)
      fraction = position-fromIntegral index
  first <- peekElemOff table index
  second <- peekElemOff table (index+1)
  pure (first+(second-first)*fraction)
{-# INLINE sineUnit #-}

-- The fixed instrument oscillators have a nonnegative sub-cycle increment.
-- The general wrapper remains necessary for PM and arbitrary harmonics.
advancePhase :: Double -> Double -> Double
advancePhase phase step = let x = phase+step in if x < 1 then x else x-1
{-# INLINE advancePhase #-}

wrapPhase :: Double -> Double
wrapPhase phase = phase-fromIntegral (floor phase :: Int)
{-# INLINE wrapPhase #-}

polyBlep :: Double -> Double -> Double
polyBlep phase dt
  | phase < dt = let t = phase/dt in t+t-t*t-1
  | phase > 1-dt = let t = (phase-1)/dt in t*t+t+t+1
  | otherwise = 0
{-# INLINE polyBlep #-}
