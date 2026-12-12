{-# LANGUAGE BangPatterns #-}
module Aya.Field.Synthesis (renderField) where

import Aya.Field.Types
import Control.Monad (forM_, when)
import Control.Monad.ST (ST)
import Data.Bits (shiftR, xor)
import qualified Data.Text as T
import qualified Data.Vector.Storable as V
import qualified Data.Vector.Storable.Mutable as MV
import Data.Word (Word64)

type Bus s = MV.MVector s Float

-- | Interleaved LR, 48 kHz. Linear sum, with headroom above full scale.
-- All state belongs to this render. A gesture has no access to the other
-- gestures' excitation, clock, reflections or random stream.
renderField :: Plan -> V.Vector Float
renderField (Plan frames seed0 level spans) = V.create $ do
  out <- MV.replicate (2*frames) 0
  forM_ spans $ \(Span first end g) -> do
    let n = min frames end - first
        key = T.foldl' (\h c -> (h `xor` fromIntegral (fromEnum c)) * 1099511628211)
                       (seed0 `xor` 14695981039346656037) (gestureId g)
    raw <- MV.replicate (2*n) 0
    atmosphere raw key g
    scatter raw key g
    case source g of
      Resonance hz -> sing raw key g hz
      _ -> pure ()
    listen raw out first level g
  pure out

-- SplitMix64 finalizer. Separate addresses keep a local edit to one layer
-- from consuming draws belonging to its neighbours.
hash :: Word64 -> Word64
hash key = z2 `xor` (z2 `shiftR` 31)
  where
    z0 = key + 0x9e3779b97f4a7c15
    z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
    z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb
{-# INLINE hash #-}

unit :: Word64 -> Double
unit x = fromIntegral (hash x `shiftR` 11) * (1 / 9007199254740992)
{-# INLINE unit #-}

white :: Word64 -> Double
white x = 2*unit x-1
{-# INLINE white #-}

smooth :: Double -> Double
smooth x = let u = max 0 (min 1 x) in u*u*(3-2*u)
{-# INLINE smooth #-}

-- Rounded rise, asymmetric decay. The first three controls describe instants.
hump :: Double -> Double -> Double -> Double -> Double
hump a peak end t = smooth ((t-a)/(peak-a)) * smooth ((end-t)/(end-peak))

drift :: Word64 -> Double -> Double
drift key pos = x + (white (key+i+1)-x) * smooth frac
  where
    (i,frac) = properFraction (abs pos)
    x = white (key+i)

tau :: Double
tau = 2*pi

-- Each fragment has a fixed lateral angle in the source's local coordinates.
-- The far ear receives the same waveform up to 0.58 ms later and attenuated.
data Placement = Placement !Int !Int !Double !Double

placement :: Double -> Placement
placement p = Placement (2*max 0 lag) (1-2*min 0 lag) (sqrt (1-q)) (sqrt (1+q))
  where
    lag = round (0.00058 * frameRate * p)
    q = p * 0.9

deposit :: Bus s -> Placement -> Int -> Double -> ST s ()
deposit buf (Placement l r a b) i x = do
  MV.modify buf (+ realToFrac (a*x)) (2*i+l)
  MV.modify buf (+ realToFrac (b*x)) (2*i+r)
{-# INLINE deposit #-}

limit :: Bus s -> Placement -> Int
limit buf (Placement l r _ _) = (MV.length buf - max l r + 1) `quot` 2

-- Coloured turbulences use a pole pair with zeros at DC and Nyquist.
-- For variance 1/3 in the excitation, the factor below gives unit RMS for
-- fixed poles. Change energy continuously between 1 ms control samples.
band :: Bus s -> Word64 -> Double -> Double -> (Double -> Double) -> (Double -> Double) -> ST s ()
band buf key azimuth bandwidth pitch energy = section 0 0 0 0 0 (energy 0)
  where
    pos = placement azimuth
    stop = limit buf pos
    r = exp (-pi * bandwidth / frameRate)
    rr = r*r
    norm = sqrt (1.5*(1-rr))
    section !i !x1 !x2 !y1 !y2 !level
      | i >= stop = pure ()
      | otherwise = loop i x1 x2 y1 y2 level
      where
        end = min stop (i+48)
        t = fromIntegral end/frameRate
        target = energy t
        delta = (target-level)/fromIntegral (end-i)
        a = 2*r*cos (tau * pitch t/frameRate)
        loop !j !u !v !w !z !amplitude
          | j == end = section end u v w z target
          | otherwise = do
              let noise = white (key+fromIntegral j)
                  y = norm*(noise-v) + a*w - rr*z
              deposit buf pos j (amplitude*y)
              loop (j+1) noise u y w (amplitude+delta)

-- The sea arrives in several fronts. Bass is already moving when the lip
-- falls. Foam lingers to either side, then shingle turns over on the return.
atmosphere :: Bus s -> Word64 -> Gesture -> ST s ()
atmosphere buf key g = case source g of
  Breaker -> do
    layer 1 0.04 67 54 0.044 $ \t -> swell t + 0.35*breakAt 0 t
    layer 2 (-0.53) 128 140 0.026 $ \t -> swell t + 0.9*breakAt (-0.025) t
    layer 3 0.62 197 193 0.027 $ \t -> swell t + 0.8*breakAt 0.023 t
    forM_ (zip [10,20,30] [-0.93,-0.06,0.88]) $ \(i,x) -> do
      let offset = x * 0.047
          hit = breakAt offset
          rush t = 0.58*hit t + 0.84*runup offset t + 0.42*backwash offset t
      layer i x 435 430 0.025 $ \t -> 0.2*swell t + hit t + 0.38*runup offset t
      layer (i+1) x 1150 1410 0.016 rush
      layer (i+2) x 3190 3700 0.010 $ \t -> rush t + 0.17*backwash offset t
      layer (i+3) x 7500 5400 0.0055 $ \t -> 0.38*hit t + runup offset t
  Brook -> do
    layer 1 0.12 137 109 0.009 (const 1)
    forM_ (zip [10,20,30] [-0.84,0.03,0.9]) $ \(i,x) -> do
      let over t = 0.9+0.39*drift (key+38) (0.76*t+0.58*x)+0.21*drift (key+33) (9.24*t+0.21*x)
      layer i x 360 405 0.0081 over
      layer (i+1) x 1040 1200 0.0072 over
      layer (i+2) x 3020 3100 0.0062 over
      layer (i+3) x 6550 5100 0.0036 over
  Rain -> forM_ (zip [10,20,30] [-0.94,-0.08,0.9]) $ \(i,x) -> do
    layer i x 273 300 0.006 (const 1)
    layer (i+1) x 920 1180 0.0095 (const 1)
    layer (i+2) x 2600 3500 0.0089 (const 1)
    layer (i+3) x 7110 5880 0.0071 (const 1)
  Wind -> do
    let gust t = 0.81 + 0.27*drift (key+5) (0.46*t) + 0.16*drift (key+6) (1.12*t)
        edge t = gust t * gust t
    layer 1 0.05 50 45 0.024 edge
    forM_ (zip [10,20] [-0.82,0.84]) $ \(i,x) -> do
      layer i x 106 100 0.024 gust
      layer (i+1) x 258 230 0.013 gust
      layer (i+2) x 733 840 0.009 edge
      layer (i+3) x 2650 2900 0.0056 edge
      layer (i+4) x 6250 4800 0.0026 edge
      moving (i+5) x (\t -> (305+83*x)*gust t+108) 31 0.007 edge
      moving (i+6) x (\t -> (691-106*x)*gust t+135) 68 0.0027 edge
  Breath -> do
    let air t = hump 0 0.38 1 (local t) * (0.94 + 0.09*drift (key+9) (19*t))
        close a b t = a + (b-a)*smooth (local t)
    moving 1 0.02 (close 840 395) 285 0.028 air
    moving 2 (-0.13) (close 1570 970) 363 0.026 air
    moving 3 0.22 (close 3020 2220) 712 0.018 air
    layer 4 0 5240 3250 0.010 air
    layer 5 (-0.22) 221 204 0.016 air
  Wade -> do
    layer 1 0 96 59 0.064 $ \t -> hump 0 0.064 0.33 (local t)
    layer 2 0.22 338 263 0.052 $ \t -> hump 0 0.09 0.49 (local t)
    layer 3 (-0.58) 1140 1103 0.033 splash
    layer 4 0.7 3420 3650 0.020 splash
    layer 5 (-0.46) 6000 4800 0.012 splash
  Shingle -> do
    layer 1 0 104 83 0.056 $ \t -> hump 0 0.085 0.34 (local t)
    layer 2 0.1 411 355 0.025 crunch
    layer 3 (-0.21) 1350 1340 0.019 crunch
    layer 4 0.38 4050 3800 0.015 crunch
  Drop -> pure ()
  Resonance _ -> pure ()
  where
    local t = t / duration g
    swell t = hump (-0.11) 0.275 0.62 (local t)
    breakAt x t = hump 0.225 0.306 0.56 (local t-x)
    runup x t = hump 0.274 0.462 0.814 (local t-x)
    backwash x t = hump 0.516 0.753 1.02 (local t+x)
    splash t = hump 0.03 0.138 0.578 (local t) + 0.38*hump 0.35 0.497 0.85 (local t)
    crunch t = hump 0 0.102 0.32 (local t) + 0.73*hump 0.18 0.38 0.68 (local t)
    layer i x hz = moving i x (const hz)
    moving i x hz bw level shape = band buf k (x*width g) bw hz amp
      where
        k = hash (key+i)
        colour = 1 + (brightness g-0.5)*min 1.58 (hz 0/2400)
        amp t = level * colour * shape t * sqrt (valueAt (activity g) t) *
          (1 + 0.17*drift (k+73) (1.58*t) + 0.16*drift (k+137) (6.41*t) +
               0.09*drift (k+194) (28.17*t))

-- A single exponentially damped mode. The rising frequency of a shallow
-- bubble is integrated by rotating the complex phase increment itself.
-- Stop after six time constants, keeping the swept fundamental below 19 kHz.
grain :: Bus s -> Double -> Double -> Double -> Double -> Double -> Double -> ST s ()
grain buf t p amp hz damping liftPerDecay = loop first 0 amp (sin angle) (cos angle)
  where
    pos = placement p
    first = round (t * frameRate)
    end = min (limit buf pos) (first + ceiling (6*frameRate/damping))
    angle = tau * hz/frameRate
    decay = exp (-damping/frameRate)
    acceleration = angle * damping/frameRate * min liftPerDecay ((19000/hz-1)/6)
    sn = sin acceleration
    cs = cos acceleration
    loop !i !s !c !ds !dc
      | i >= end = pure ()
      | otherwise = do
          deposit buf pos i s
          loop (i+1) ((s*dc+c*ds)*decay) ((c*dc-s*ds)*decay) (ds*cs+dc*sn) (dc*cs-ds*sn)

-- K. van den Doel (2005), eq. 5. Radius in mm. Decay and pitch remain
-- coupled even when the distribution of particle sizes changes.
bubble :: Bus s -> Double -> Double -> Double -> Double -> Double -> ST s ()
bubble buf t p amp radius rise = grain buf t p amp hz damping rise
  where
    hz = min 13900 (3000 / radius)
    damping = 0.043*hz + 0.0014*hz*sqrt hz

scatter :: Bus s -> Word64 -> Gesture -> ST s ()
scatter buf key g = case source g of
  Brook -> do
    cloud 1 2890 $ \r t p energy -> do
      let stream = drift (key+632) (t*2.2 + p*1.28)
          radius = (0.38 + 4.5*r 1*r 1*r 1)*(1+0.26*stream)
          level = 0.013 * energy * (1+0.50*stream)
      bubble buf t p level radius (0.002+0.056*r 3*r 3)
    cloud 2 154 $ \r t p energy -> do
      let radius = 4.7+7.1*r 1
      bubble buf t p (0.013*energy) radius (0.056*r 4)
      bubble buf (t+0.003+0.026*r 5) p (0.011*energy) (radius*0.42) (0.095*r 6)
    cloud 3 46 $ \r t p e -> droplet r t p (e*0.047)
    -- A small pocket at a rock releases a family of bubbles, progressively
    -- smaller and brighter, from almost the same point in the stereo field.
    cloud 4 17 $ \r t p e -> do
      let size = 3.1+5.6*r 3
          a = 0.044*e*(0.9+0.60*drift (key+239) (2.87*t+0.41*p))
      forM_ [0..6 :: Word64] $ \j -> do
        let u = fromIntegral j/6
            dt = u*(0.026+0.052*r 2)+0.008*r (27+j)
            radius = size*(1-0.7*u)*(0.77+0.41*r (37+j))
        bubble buf (t+dt) (p*(1-0.16*u)) (a*(1-0.69*u)) radius (0.017+0.049*r (47+j))
  Rain -> do
    cloud 1 1370 $ \r t p e -> do
      let hz = 1350 + 10700*r 2
          amp = e*(0.023+0.043*r 4)
      grain buf t p amp hz (0.48*hz) 0
      when (r 1 < 0.21) $ bubble buf (t+0.001+0.003*r 6) p (0.45*amp) (0.24+0.64*r 5) 0.008
    -- Impacts on nearby wet leaves and on a hard roof.
    cloud 2 68 $ \r t p e -> do
      let fundamental = 470+1300*r 1
      grain buf t p (0.081*e) fundamental 379 0
      grain buf t p (0.059*e) (fundamental*2.47) 522 0
      grain buf (t+0.0015) p (0.036*e) (5300+5730*r 2) 1680 0
    cloud 3 9 $ \r t p e -> droplet r t p (e*0.048)
    cloud 4 21 $ \r t p e -> do
      let board = 330+95*p+39*r 1
          level = e*(0.055+0.035*r 2)
      grain buf t p level board 213 0
      grain buf t p (0.58*level) (2.87*board) 271 0
      grain buf t p (0.44*level) (6.1*board) 559 0
      grain buf (t+0.003+0.006*r 6) p (0.34*level) (7.52*board) 824 0
  Breaker -> do
    let sweep x u = hump 0.2 0.36 0.64 (u-0.064*x) + 0.54*hump 0.43 0.59 0.95 (u+0.044*x)
    cloud 1 2380 $ \r t p e -> do
      let u = t/len
          size = (0.32+5.9*r 1*r 1)*(1.52-u)
      bubble buf t p (0.014*e*sweep p u) size (0.002+0.026*r 3)
    cloud 2 1790 $ \r t p e -> do
      let froth = hump 0.274 0.498 0.952 (t/len-0.04*p)
      bubble buf t p (0.024*e*froth) (0.23+0.59*r 1) (0.044*r 3)
    cloud 3 228 $ \r t p e -> do
      let u = t/len
          churning = hump 0.212 0.34 0.508 (u-0.047*p)
      bubble buf t p (0.018*e*churning) (6+17*r 1) (0.014*r 6)
    cloud 4 380 $ \r t p e ->
      pebble r t p (e*0.039*hump 0.51 0.734 1.0 (t/len+0.034*p))
    cloud 5 71 $ \r t p e -> droplet r t p (e*0.048*sweep p (t/len))
  Drop -> do
    let r i = unit (key+1001+i)
        strength = valueAt (activity g) 0
    droplet r (min 0.005 (0.08*len)) 0 (0.30*strength)
    cloud 1 24 $ \u t p e -> when (t < 0.18) $
      bubble buf t p (0.046*e*exp (-15*t)) (0.34+1.45*u 1) 0.064
  Wade -> do
    let wash t = hump 0 0.144 0.48 (t/len) + 0.55*hump 0.339 0.485 0.848 (t/len)
    cloud 1 2230 $ \r t p e ->
      bubble buf t p (0.018*e*wash t) (0.33+5.1*r 1*r 1) (0.07*r 3)
    cloud 2 87 $ \r t p e ->
      bubble buf t p (0.045*e*wash t) (6+12*r 1) (0.092*r 3)
    cloud 3 242 $ \r t p e -> droplet r t p (0.077*e*hump 0.12 0.32 0.88 (t/len))
  Shingle -> cloud 1 617 $ \r t p e -> do
    let u = t / len
    pebble r t p (0.109*e*(hump 0 0.084 0.36 u + 0.72*hump 0.179 0.386 0.749 u))
  _ -> pure ()
  where
    len = duration g
    -- Thin a jittered population of candidates. Varying activity leaves the
    -- marks of surviving particles intact, including their acoustic identity.
    cloud salt density draw = loop 0
      where
        base = hash (key+4100+salt)
        count = ceiling (2*density*len) :: Int
        loop i
          | i >= count = pure ()
          | otherwise = do
              let index = hash (base+fromIntegral i)
                  r j = unit (index+j)
                  t = (fromIntegral i + r 21)/(2*density)
                  p = (2*r 20-1)*width g
                  spray = 1 + 0.42*drift (base+3) (7.3*t + 0.53*p) + 0.26*drift (base+7) (37*t)
                  -- A splash has one orientation, shared by all its modes.
                  -- Giving every impulse the same polarity builds up DC as
                  -- the water gets denser. Shingle has one contact surface.
                  polarity = if source g == Shingle || r 23 < 0.5 then 1 else -1
                  strength = polarity * (0.16+1.24*r 17*r 17) * spray
              when (t < len && 2*r 19 < valueAt (activity g) t) (draw r t p strength)
              loop (i+1)
    pebble r t p level = when (abs level > 1e-7) $ do
      let f = 1120 + 5150*r 2
      grain buf t p level f (610+693*r 3) 0
      grain buf (t+0.00033) p (0.54*level) (1.79*f) (1190+453*r 4) 0
      grain buf (t+0.001+0.009*r 5) p (0.37*level) (0.78*f) (461+360*r 6) 0
    droplet r t p level = when (abs level > 1e-7) $ do
      let size = (0.64+3.24*r 1) * (1.35-0.7*brightness g)
          lag = 0.0014 + 0.0054*r 2
      grain buf t p (0.87*level) (1250+4120*r 3) 1600 0
      grain buf t p (0.41*level) (6300+3800*r 4) 2350 0
      bubble buf (t+lag) p level size (0.026+0.086*r 6)
      bubble buf (t+2*lag) p (0.42*level) (0.46*size) (0.018+0.043*r 7)

-- Continuously integrated frequency carries the residue of an air column,
-- or a rough bowing sound at high activity.
sing :: Bus s -> Word64 -> Gesture -> Curve -> ST s ()
sing buf key g hz = loop 0 0 0
  where
    pos = placement 0
    loop !i !phase !shadow
      | i >= limit buf pos = pure ()
      | otherwise = do
          let t = fromIntegral i/frameRate
              f = valueAt hz t
              q = valueAt (activity g) t
              rough = max 0 (q-1)
              turbulence = drift key (11*t) + 0.4*drift (key+200) (83*t)
              delta = tau*f*(1+0.0009*turbulence+0.019*rough*turbulence)/frameRate
              tone = sin phase + 0.074*sin shadow + brightness g *
                       (0.45*sin (2*phase)+0.118*sin (3*phase)+0.041*sin (4*phase))
              level = 0.119*q*(1+0.040*turbulence+rough*0.36*drift (key+900) (93*t))
          deposit buf pos i (tone*level)
          loop (i+1) (phase+delta) (shadow+delta*1.0023)

-- Near air preserves spray. At depth, the direct sound darkens faster than
-- the early reflections. Crossed taps share the same source and stereo base.
-- Every tap stays inside this gesture, including its final release.
listen :: Bus s -> Bus s -> Int -> Double -> Gesture -> ST s ()
listen raw out first master g = loop 0 0 0
  where
    n = MV.length raw `quot` 2
    attack = min (n `quot` 5) (case source g of
      Drop -> 64
      Shingle -> 125
      Wade -> 240
      _ -> 1152)
    release = min (n `quot` 4) 3500
    tap i delay ch
      | i < delay = pure 0
      | otherwise = realToFrac <$> MV.read raw (2*(i-delay)+ch)
    loop !i !lpL !lpR
      | i == n = pure ()
      | otherwise = do
          let t = fromIntegral i/frameRate
              d = valueAt (distance g) t
              p = valueAt (pan g) t
              edge = smooth (fromIntegral i / fromIntegral attack) *
                     smooth (fromIntegral (n-1-i) / fromIntegral release)
              volume = master * valueAt (gain g) t * edge * sqrt (2.5/(1.5+d))
              air = 1-exp ((-tau/frameRate)*min 21600 (20800/(1+0.121*d)))
              bounce = 0.102+0.10*d/(5+d)
              left = volume * sqrt (1-p)
              right = volume * sqrt (1+p)
          l <- tap i 0 0
          r <- tap i 0 1
          l1 <- tap i 411 1
          r1 <- tap i 613 0
          l2 <- tap i 1137 0
          r2 <- tap i 1291 1
          l3 <- tap i 2203 1
          r3 <- tap i 2467 0
          l4 <- tap i 3863 0
          r4 <- tap i 3527 1
          let wetL = l + bounce*(l1 - 0.63*l2 + 0.51*l3 + 0.31*l4)
              wetR = r + bounce*(r1 - 0.63*r2 + 0.51*r3 + 0.31*r4)
              x = lpL + air*(wetL-lpL)
              y = lpR + air*(wetR-lpR)
              j = 2*(first+i)
          MV.modify out (+ realToFrac (x*left)) j
          MV.modify out (+ realToFrac (y*right)) (j+1)
          loop (i+1) x y
