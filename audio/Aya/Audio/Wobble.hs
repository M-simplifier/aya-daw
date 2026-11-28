{-# LANGUAGE BangPatterns #-}
module Aya.Audio.Wobble (wobbleSource) where

-- Shared oscillator phase keeps each band on the note's harmonic series.
-- Two adjacent carriers interpolate a formant centre, as in phase-aligned
-- formant synthesis. The finite cosine window gives exactly two pairs of
-- sidebands at fixed controls. There is no feedback or hard waveshaping.
wobbleSource :: (Double -> IO Double) -> Double -> Double -> Double -> Double -> Double -> Double -> IO (Double, Double)
wobbleSource sine pitch phase motionPhase brightness resonance onset = do
  !fundamental <- sine phase
  !cycleCos <- sine (phase + 0.25)
  !vowelCos <- sine (motionPhase + 0.34 * motionPhase * (1-motionPhase) + 0.25)
  let open = 0.5 - 0.5 * vowelCos
      jaw = open*open*(3-2*open)
      tongue = open*(1.72-0.72*open)
      bodyHz = 315 + 120*brightness + (570+160*brightness)*jaw
      vowelHz = 850 + 410*brightness + (690+750*brightness)*tongue
      biteHz = 1860 + 1260*brightness + (480+860*brightness)*jaw
      pulseWindow = 1 + (0.87-0.47*resonance)*cycleCos
        + (0.24-0.16*resonance)*(2*cycleCos*cycleCos-1)
      root = (0.25-0.10*brightness)*fundamental
  !lower <- formant sine pitch phase bodyHz 0.25
  !upper <- formant sine pitch phase vowelHz 0.08
  !teeth <- formant sine pitch phase biteHz 0.43
  let throat = (0.24+0.20*resonance)*lower
      vowel = (0.09+0.22*resonance+0.10*brightness)*upper
      bite = brightness*brightness*(0.07+0.10*jaw+0.08*onset)*teeth
      body = (0.37+0.63*jaw+0.16*onset)*(pulseWindow*(throat+vowel)+bite)
  pure (root,body)
{-# INLINE wobbleSource #-}

formant :: (Double -> IO Double) -> Double -> Double -> Double -> Double -> IO Double
formant sine pitch phase centre offset
  | edge <= 0 = pure 0
  | otherwise = do
      below <- sine (fromIntegral lower*phase + offset)
      above <- sine (fromIntegral (lower+1)*phase + offset)
      pure $! edge * (below+blend*(above-below))
  where
    -- The lowest sideband is at least the second harmonic, leaving the
    -- fundamental independent of the vowels. Use an upper bound on the
    -- highest sideband that varies smoothly as the carrier pair changes.
    partial = max 4 (centre/pitch)
    lower = floor partial :: Int
    weight = partial - fromIntegral lower
    blend = weight*weight*(3-2*weight)
    upperBoundHz = (partial+3)*pitch
    margin = max 0 (min 1 ((18000-upperBoundHz)/4000))
    edge = margin*margin*(3-2*margin)
{-# INLINE formant #-}
