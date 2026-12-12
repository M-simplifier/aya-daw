{-# LANGUAGE OverloadedStrings #-}
module Aya.Export.Bundle (writeBundle) where

import Aya.Project (DomainError, problem)
import Data.Aeson (Value, encode)
import qualified Data.ByteString.Lazy as LBS
import qualified Data.Text as Text
import System.Directory (createDirectory, createDirectoryIfMissing, doesPathExist,
  makeAbsolute, pathIsSymbolicLink, renameDirectory)
import System.FilePath ((</>), dropTrailingPathSeparator, isValid, takeDirectory, takeFileName)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.IO.Temp (withTempDirectory)

-- The callback gets a publication directory and a separate scratch parent.
-- Only a successful, closed set of files and its manifest become visible.
writeBundle :: FilePath -> (FilePath -> FilePath -> IO (Either [DomainError] Value))
            -> IO (Either [DomainError] Value)
writeBundle requested render = do
  result <- tryIOError (publish requested render)
  pure $ case result of
    Left failure -> Left (problem "output" "io" (Text.pack (show failure)))
    Right report -> report

publish :: FilePath -> (FilePath -> FilePath -> IO (Either [DomainError] Value))
        -> IO (Either [DomainError] Value)
publish requested render
  | null name || name == "." || name == ".." || not (isValid requested) =
      pure (Left (problem "output" "path" "Choose a new named export directory"))
  | otherwise = do
      destination <- dropTrailingPathSeparator <$> makeAbsolute requested
      exists <- occupied destination
      if exists then pure alreadyExists else do
        let parent = takeDirectory destination
        createDirectoryIfMissing True parent
        withTempDirectory parent ".aya-export-" $ \staging -> do
          let bundle = staging </> "bundle"
          createDirectory bundle
          result <- render bundle staging
          case result of
            Left errors -> pure (Left errors)
            Right report -> do
              LBS.writeFile (bundle </> "manifest.json") (encode report)
              appeared <- occupied destination
              if appeared then pure alreadyExists else do
                renameDirectory bundle destination
                pure (Right report)
  where
    name = takeFileName (dropTrailingPathSeparator requested)
    alreadyExists = Left (problem "output" "exists" "Choose a directory that does not already exist")
    occupied path = do
      exists <- doesPathExist path
      if exists then pure True else do
        link <- tryIOError (pathIsSymbolicLink path)
        case link of
          Right isLink -> pure isLink
          Left failure | isDoesNotExistError failure -> pure False
                       | otherwise -> ioError failure
