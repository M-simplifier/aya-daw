{-# LANGUAGE BangPatterns #-}
-- | Private, in-process snapshots. A region names part of any freshly
-- installed instance of one fixed plan. It never holds an absolute address.
module Aya.Audio.Checkpoint
  ( Region, region, within, ringSlices
  , Snapshot, capture, restore, snapshotBytes
  ) where

import Data.Word (Word8)
import qualified Data.Vector.Storable as Vector
import qualified Data.Vector.Storable.Mutable as Mutable
import Foreign (Ptr, copyBytes, plusPtr)

data Region r = Region !Int !(r -> Ptr Word8)

region :: (r -> Ptr a) -> Int -> Int -> Region r
region field !offset !bytes = Region bytes (\r -> field r `plusPtr` offset)

within :: (r -> a) -> Region a -> Region r
within part (Region bytes locate) = Region bytes (locate . part)

regionBytes :: [Region r] -> Int
regionBytes = sum . map (\(Region bytes _) -> bytes)

-- The last count cells preceding the next write cursor, in ring units.
-- Each slice has a physical start and a length. 0 <= count <= capacity.
ringSlices :: Int -> Int -> Int -> [(Int,Int)]
ringSlices capacity cursor count =
  let first = (cursor + capacity - count) `rem` capacity
      part = min count (capacity - first)
  in [(first,part) | part > 0] ++ [(0,count-part) | count > part]

data Snapshot r = Snapshot ![Region r] !(Vector.Vector Word8)

snapshotBytes :: Snapshot r -> Int
snapshotBytes (Snapshot _ bytes) = Vector.length bytes

-- The same layout drives both directions. One detached allocation per
-- checkpoint, even for a delay history split across its wrap point.
transfer :: (Ptr Word8 -> Ptr Word8 -> Int -> IO ())
         -> r -> [Region r] -> Ptr Word8 -> IO ()
transfer _ _ [] _ = pure ()
transfer move r (Region bytes locate : rest) packed = do
  move packed (locate r) bytes
  transfer move r rest (packed `plusPtr` bytes)

capture :: r -> [Region r] -> IO (Snapshot r)
capture r layout = do
  bytes <- Mutable.new (regionBytes layout)
  Mutable.unsafeWith bytes (transfer copyBytes r layout)
  Snapshot layout <$> Vector.unsafeFreeze bytes

restore :: Snapshot r -> r -> IO ()
restore (Snapshot layout bytes) r =
  Vector.unsafeWith bytes (transfer (flip copyBytes) r layout)
