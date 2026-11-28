module Aya.Audio.Oscillator (sineSize, sineSample, wrapPhase, polyBlep) where

import Foreign (Ptr, peekElemOff)

sineSize :: Int
sineSize = 8192

sineSample :: Ptr Double -> Double -> IO Double
sineSample table phase = do
  let position = wrapPhase phase*fromIntegral sineSize
      index = min (sineSize-1) (floor position)
      fraction = position-fromIntegral index
  first <- peekElemOff table index
  second <- peekElemOff table (index+1)
  pure (first+(second-first)*fraction)
{-# INLINE sineSample #-}

wrapPhase :: Double -> Double
wrapPhase phase = phase-fromIntegral (floor phase :: Int)
{-# INLINE wrapPhase #-}

polyBlep :: Double -> Double -> Double
polyBlep phase dt
  | phase < dt = let t = phase/dt in t+t-t*t-1
  | phase > 1-dt = let t = (phase-1)/dt in t*t+t+t+1
  | otherwise = 0
{-# INLINE polyBlep #-}
