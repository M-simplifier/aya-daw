{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Aya.Field
import Control.Monad (forM_, unless)
import Data.Aeson (eitherDecodeStrict')
import Data.Either (isLeft)
import qualified Data.Vector.Storable as V

check :: String -> Bool -> IO ()
check what ok = unless ok (fail what)

prepare :: Scene -> IO Plan
prepare = either (fail . show) pure . prepareField

main :: IO ()
main = do
  checkInput
  checkRouting
  checkAcoustics
  putStrLn "Field tests passed"

checkInput :: IO ()
checkInput = do
  let g = gesture "pool" Drop 0 0.12
      scene = Scene 0.2 1729 1 [g]
      bad msg s = check msg (isLeft (prepareField s))
      invalid msg t = check msg (isLeft (eitherDecodeStrict' t :: Either String Scene))
  bad "reject duplicate ids" scene {gestures = [g,g]}
  bad "reject an empty scene" scene {gestures = []}
  bad "reject a gesture that outlasts the scene" scene {gestures = [g {start = 0.1}]}
  bad "reject NaN" scene {seconds = 0/0}
  bad "reject non-finite frequency" scene {gestures = [g {source = Resonance (Constant (1/0))}]}
  bad "reject a zero-length path" scene {gestures = [g {pan = Path []}]}
  bad "reject tied knots" scene {gestures = [g {pan = Path [(0,-1),(0,1)]}]}
  bad "reject a path outside its gesture" scene {gestures = [g {gain = Path [(0,1),(0.2,1)]}]}
  bad "reject an out-of-bounds control" scene {gestures = [g {width = 1.1}]}
  invalid "reject source typo" "{\"seconds\":1,\"seed\":0,\"gestures\":[{\"id\":\"a\",\"source\":\"broke\",\"seconds\":1}]}"
  invalid "reject control typo" "{\"seconds\":1,\"seed\":0,\"gestures\":[{\"id\":\"a\",\"source\":\"wind\",\"seconds\":1,\"pain\":0}]}"
  invalid "reject unused hz" "{\"seconds\":1,\"seed\":0,\"gestures\":[{\"id\":\"a\",\"source\":\"wind\",\"seconds\":1,\"hz\":550}]}"
  fromJSON <- either fail pure (eitherDecodeStrict'
    "{\"seconds\":0.2,\"seed\":1729,\"gestures\":[{\"id\":\"pool\",\"source\":\"drop\",\"seconds\":0.12}]}")
  check "defaults agree with the Haskell constructor" (fromJSON == scene)
  let lane = Path [(0.25,-1),(0.75,1)]
  check "hold outside curve and cubic easing inside"
    (map (valueAt lane) [0,0.25,0.375,0.5,0.75,1] == [-1,-1,-0.6875,0,1,1])

checkRouting :: IO ()
checkRouting = do
  let a = (gesture "shore" Breaker 0.053 0.26) {group = "sea"}
      b = (gesture "rain" Rain 0.12 0.19) {group = "sky"}
      c = (gesture "spray" Wade 0.15 0.08) {group = "sea"}
      scene = Scene 0.4 641 0.4 [a,b,c]
      render = fmap renderField . prepare
  allGroups <- prepare scene
  check "length is rounded once at 48 kHz" (fieldFrames allGroups == 19200)
  check "group order and missing group" (fieldGroups allGroups == ["sea","sky"] && selectGroup "absent" allGroups == Nothing)
  let samples = renderField allGroups
      stem name = maybe (fail "missing group") (pure . renderField) (selectGroup name allGroups)
  sea <- stem "sea"
  sky <- stem "sky"
  isolated <- render scene {gestures = [a,c]}
  check "group selection preserves identity" (sea == isolated)
  check "stems sum to mix, allowing Float associativity" $
    V.all (\x -> abs x < 1e-6) (V.zipWith3 (\s l r -> s-(l+r)) samples sea sky)
  check "leading silence, zero attack sample" (V.all (==0) (V.take (2*2545) samples))
  check "trailing silence, zero end sample" (V.all (==0) (V.drop (2*15023) samples))
  changed <- render scene {seed=642}
  check "changing seed changes texture" (changed /= samples)
  silent <- render scene {fieldGain=0}
  check "zero scene gain" (V.all (==0) silent)
  moved <- render scene {gestures=[a {start=0.063}]}
  original <- render scene {gestures=[a]}
  check "moving one gesture translates its exact acoustic history" $
    V.drop 960 moved == V.take (V.length original-960) original

checkAcoustics :: IO ()
checkAcoustics = do
  let sources = [Breaker,Brook,Rain,Wind,Drop,Wade,Shingle,Breath,Resonance (Constant 440)]
      render g = renderField <$> prepare (Scene 0.25 777 1 [g])
  forM_ sources $ \src -> do
    let g = (gesture "listen" src 0 0.25) {pan = Constant (-1)}
    x <- render g
    check ("finite, audible left: " ++ show src) $
      V.length x == 24000 && V.all (\a -> abs a < 4) x && V.any (\a -> abs a > 0.001) x
    check ("full left silences right: " ++ show src) $
      V.ifoldl' (\ok i a -> ok && (even i || a == 0)) True x
    far <- render g {distance = Constant 100}
    check ("source recedes: " ++ show src) (power far < 0.25 * power x)
  -- A sinusoidal projection is independent of the resonator's implementation.
  -- A summed phase, a wrong clock or a detuned octave fails this check.
  tone <- render (gesture "pipe" (Resonance (Constant 440)) 0 0.25)
  let component :: Double -> Double
      component hz = sum [mag sin ** 2, mag cos ** 2]
        where
          mag wave = V.ifoldl' (\acc i a ->
            if odd i then acc else acc + realToFrac a * wave (pi*hz*fromIntegral i/48000)) 0 tone
  check "tone resonates at A4" (component 440 > 200*max (component 400) (component 480))
  -- A fixed polarity for every bubble can shift the entire bed above zero.
  water <- renderField <$> prepare (Scene 1 1931 1 [gesture "mill" Brook 0 1])
  let dc = abs (V.sum water / realToFrac (V.length water))
  check "dense stream has no substantial DC bias" (dc < 0.0005)
  where
    power = V.foldl' (\p x -> p+x*x) 0
