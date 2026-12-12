{-# LANGUAGE OverloadedStrings #-}
module Aya.Plugin.Clap.Native
  ( Host, PluginIO, fileIO
  , withLibrary, descriptors, select, describeSelected, ports, stereoEffect
  , hasState, hasRenderMode, needsRealtime, parameters, setParameters
  , loadState, saveState, stateCapacity
  , blockFrames, begin, processBlock, finish, reportedTail, publish
  ) where

#include "aya_clap.h"

import Aya.Project (DomainError, problem)
import Control.Concurrent (runInBoundThread)
import Control.Exception (bracket)
import Control.Monad (forM, unless, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Data.Aeson (ToJSON(..), Value, object, (.=))
import Data.Bits ((.&.))
import qualified Data.ByteString as BS
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as UTF8
import Data.Text.Encoding.Error (lenientDecode)
import Data.Word (Word8, Word32)
import Foreign
  ( Ptr, alloca, allocaBytesAligned, castPtr, nullPtr
  , peek, peekByteOff, peekElemOff, plusPtr, withArray
  )
import Foreign.C (CChar, CDouble(..), CInt(..), CSize(..), CString, CWString, withCWString)
import Foreign.ForeignPtr (mallocForeignPtrBytes, withForeignPtr)
import System.IO.Error (tryIOError)

data Host
data Descriptor
data AudioPortInfo
data ParamInfo
type PluginIO = ExceptT [DomainError] IO

foreign import ccall safe "aya_clap_open"
  cOpen :: CWString -> CString -> Ptr (Ptr Host) -> Ptr Word32 -> IO CInt
foreign import ccall safe "aya_clap_close"
  cClose :: Ptr Host -> IO ()
foreign import ccall safe "aya_clap_count"
  cCount :: Ptr Host -> IO Word32
foreign import ccall safe "aya_clap_descriptor"
  cDescriptor :: Ptr Host -> Word32 -> IO (Ptr Descriptor)
foreign import ccall unsafe "aya_clap_selected"
  cSelected :: Ptr Host -> IO (Ptr Descriptor)
foreign import ccall safe "aya_clap_select"
  cSelect :: Ptr Host -> CString -> IO CInt
foreign import ccall safe "aya_clap_callbacks"
  cCallbacks :: Ptr Host -> IO CInt
foreign import ccall safe "aya_clap_port_count"
  cPortCount :: Ptr Host -> CInt -> IO Word32
foreign import ccall safe "aya_clap_port"
  cPort :: Ptr Host -> CInt -> Word32 -> Ptr AudioPortInfo -> IO CInt
foreign import ccall safe "aya_clap_param_count"
  cParamCount :: Ptr Host -> IO Word32
foreign import ccall safe "aya_clap_param"
  cParam :: Ptr Host -> Word32 -> Ptr ParamInfo -> IO CInt
foreign import ccall safe "aya_clap_param_value"
  cParamValue :: Ptr Host -> Word32 -> Ptr CDouble -> IO CInt
foreign import ccall safe "aya_clap_param_text"
  cParamText :: Ptr Host -> Word32 -> CDouble -> CString -> Word32 -> IO CInt
foreign import ccall safe "aya_clap_set_params"
  cSetParams :: Ptr Host -> Word32 -> Ptr Word32 -> Ptr CDouble -> IO CInt
foreign import ccall unsafe "aya_clap_has_state"
  cHasState :: Ptr Host -> IO CInt
foreign import ccall unsafe "aya_clap_has_render"
  cHasRender :: Ptr Host -> IO CInt
foreign import ccall safe "aya_clap_needs_realtime"
  cNeedsRealtime :: Ptr Host -> IO CInt
foreign import ccall safe "aya_clap_load_state"
  cLoadState :: Ptr Host -> Ptr Word8 -> CSize -> IO CInt
foreign import ccall safe "aya_clap_save_state"
  cSaveState :: Ptr Host -> Ptr Word8 -> CSize -> Ptr CSize -> IO CInt
foreign import ccall safe "aya_clap_begin"
  cBegin :: Ptr Host -> CDouble -> Ptr Word32 -> IO CInt
foreign import ccall safe "aya_clap_process_block"
  cProcess :: Ptr Host -> Int64 -> Word32 -> Word32 -> Ptr Float -> Ptr Float -> IO CInt
foreign import ccall safe "aya_clap_finish"
  cFinish :: Ptr Host -> IO CInt
foreign import ccall safe "aya_clap_reported_tail"
  cTail :: Ptr Host -> Ptr Word32 -> IO CInt
foreign import ccall safe "aya_clap_publish"
  cPublish :: CWString -> CWString -> IO Word32

blockFrames :: Int
blockFrames = #{const AYA_CLAP_BLOCK}

stateCapacity :: Int
stateCapacity = 16 * 1024 * 1024

fileIO :: Text -> IO a -> PluginIO a
fileIO path action = ExceptT $ do
  result <- tryIOError action
  pure $ case result of
    Left failure -> Left (problem path "io" (Text.pack (show failure)))
    Right value -> Right value

withLibrary :: FilePath -> (Ptr Host -> PluginIO a) -> PluginIO a
withLibrary path action = ExceptT $ runInBoundThread $
  bracket acquire release (either (pure . Left) (runExceptT . action))
  where
    acquire = withCWString path $ \wide ->
      useUtf8 (Text.pack path) $ \utf8 ->
        alloca $ \out -> alloca $ \systemError -> do
          result <- cOpen wide utf8 out systemError
          if result == 0
            then Right <$> peek out
            else do
              status <- peek systemError
              pure (Left (nativeError result status))
    release = either (const (pure ())) cClose

useUtf8 :: Text -> (CString -> IO a) -> IO a
useUtf8 value = BS.useAsCString (UTF8.encodeUtf8 value)

select :: Ptr Host -> Text -> PluginIO ()
select host pluginId = check $ useUtf8 pluginId (cSelect host)

descriptors :: Ptr Host -> PluginIO [Value]
descriptors host = items "clap.plugins" (cCount host) $
  readDescriptor . cDescriptor host

describeSelected :: Ptr Host -> PluginIO Value
describeSelected host = readDescriptor (cSelected host)

readDescriptor :: IO (Ptr Descriptor) -> PluginIO Value
readDescriptor pointer = do
  info <- liftIO pointer
  when (info == nullPtr) $
    throwE (problem "clap.plugins" "descriptor" "Plugin factory returned an empty descriptor.")
  pluginId <- liftIO $ #{peek clap_plugin_descriptor_t, id} info >>= readText
  name <- liftIO $ #{peek clap_plugin_descriptor_t, name} info >>= readText
  when (Text.null pluginId || Text.null name) $
    throwE (problem "clap.plugins" "descriptor" "Plugin descriptor has an empty ID or name.")
  liftIO $ do
    vendor <- #{peek clap_plugin_descriptor_t, vendor} info >>= readText
    version <- #{peek clap_plugin_descriptor_t, version} info >>= readText
    description <- #{peek clap_plugin_descriptor_t, description} info >>= readText
    let abi = #{ptr clap_plugin_descriptor_t, clap_version} info
    major <- #{peek clap_version_t, major} abi :: IO Word32
    minor <- #{peek clap_version_t, minor} abi :: IO Word32
    revision <- #{peek clap_version_t, revision} abi :: IO Word32
    pure $ object
      [ "id" .= pluginId, "name" .= name, "vendor" .= vendor, "version" .= version
      , "description" .= description, "clapVersion" .= [major, minor, revision]
      ]

data Port = Port !Word32 !Text !Word32 !Text !Bool

instance ToJSON Port where
  toJSON (Port ident name channels kind mainPort) = object
    [ "id" .= ident, "name" .= name, "channels" .= channels, "type" .= kind
    , "main" .= mainPort
    ]

ports :: Ptr Host -> PluginIO ([Port], [Port])
ports host = (,) <$> list 1 <*> list 0
  where
    list direction =
      items "clap.ports" (cPortCount host direction) $ \index -> ExceptT $
        allocaBytesAligned #{size clap_audio_port_info_t} #{alignment clap_audio_port_info_t} $ \info ->
          runExceptT $ do
            check (cPort host direction index info)
            liftIO $ do
              ident <- #{peek clap_audio_port_info_t, id} info
              name <- readFixedText #{const CLAP_NAME_SIZE} (#{ptr clap_audio_port_info_t, name} info)
              flags <- #{peek clap_audio_port_info_t, flags} info
              channels <- #{peek clap_audio_port_info_t, channel_count} info
              kind <- #{peek clap_audio_port_info_t, port_type} info >>= readText
              pure (Port ident name channels kind (hasFlag flags #{const CLAP_AUDIO_PORT_IS_MAIN}))

stereoEffect :: ([Port], [Port]) -> Bool
stereoEffect ([leftIn], [leftOut]) = stereo leftIn && stereo leftOut
  where stereo (Port _ _ channels kind _) = channels == 2 && (kind == "" || kind == "stereo")
stereoEffect _ = False

data Parameter = Parameter
  { parameterId :: !Word32
  , parameterName :: !Text
  , parameterModule :: !Text
  , parameterFlags :: !Word32
  , parameterMin :: !Double
  , parameterMax :: !Double
  , parameterDefault :: !Double
  , parameterValue :: !(Maybe Double)
  , parameterText :: !(Maybe Text)
  }

instance ToJSON Parameter where
  toJSON p = object
    [ "id" .= parameterId p, "name" .= parameterName p, "module" .= parameterModule p
    , "min" .= parameterMin p, "max" .= parameterMax p, "default" .= parameterDefault p
    , "value" .= parameterValue p, "display" .= parameterText p, "flags" .= parameterFlags p
    , "stepped" .= hasFlag (parameterFlags p) #{const CLAP_PARAM_IS_STEPPED}
    , "readOnly" .= hasFlag (parameterFlags p) #{const CLAP_PARAM_IS_READONLY}
    , "hidden" .= hasFlag (parameterFlags p) #{const CLAP_PARAM_IS_HIDDEN}
    ]

parameters :: Ptr Host -> PluginIO [Parameter]
parameters host = do
  values <- items "clap.parameters" (cParamCount host) (parameter host)
  unless (Map.size (keyed values) == length values) $
    throwE (problem "clap.parameters" "duplicate-id" "Plugin reported duplicate parameter IDs.")
  check (cCallbacks host)
  pure values
  where keyed = Map.fromList . map (\p -> (parameterId p, ()))

parameter :: Ptr Host -> Word32 -> PluginIO Parameter
parameter host index = ExceptT $
  allocaBytesAligned #{size clap_param_info_t} #{alignment clap_param_info_t} $ \info ->
    runExceptT $ do
      check (cParam host index info)
      (ident, name, group, flags, lower, upper, def) <- liftIO $ do
        ident <- #{peek clap_param_info_t, id} info
        name <- readFixedText #{const CLAP_NAME_SIZE} (#{ptr clap_param_info_t, name} info)
        group <- readFixedText #{const CLAP_PATH_SIZE} (#{ptr clap_param_info_t, module} info)
        flags <- #{peek clap_param_info_t, flags} info
        CDouble lower <- #{peek clap_param_info_t, min_value} info
        CDouble upper <- #{peek clap_param_info_t, max_value} info
        CDouble def <- #{peek clap_param_info_t, default_value} info
        pure (ident, name, group, flags, lower, upper, def)
      unless (ident /= #{const CLAP_INVALID_ID} && all finite [lower, upper, def] &&
              lower <= def && def <= upper) $
        throwE (problem (paramPath ident) "parameter-info" "Plugin reported an invalid parameter ID or range.")
      current <- liftIO (currentValue host ident)
      display <- liftIO (traverse (currentText host ident) current)
      pure (Parameter ident name group flags lower upper def current (joinText display))
  where
    joinText (Just (Just value)) = Just value
    joinText _ = Nothing

currentValue :: Ptr Host -> Word32 -> IO (Maybe Double)
currentValue host ident = alloca $ \out -> do
  ok <- cParamValue host ident out
  if ok == 0 then pure Nothing else do
    CDouble value <- peek out
    pure (if finite value then Just value else Nothing)

currentText :: Ptr Host -> Word32 -> Double -> IO (Maybe Text)
currentText host ident value =
  allocaBytesAligned capacity 1 $ \out -> do
    ok <- cParamText host ident (CDouble value) out (fromIntegral capacity)
    if ok == 0 then pure Nothing else Just <$> readFixedText capacity out
  where capacity = #{const CLAP_NAME_SIZE}

setParameters :: Ptr Host -> Map.Map Word32 Double -> PluginIO [Value]
setParameters host overrides
  | Map.null overrides = pure []
  | otherwise = do
      catalog <- Map.fromList . map (\p -> (parameterId p, p)) <$> parameters host
      let pairs = Map.toAscList overrides
      case concatMap (validateParameter catalog) pairs of
        [] -> pure ()
        errors -> throwE errors
      check $ withArray (map fst pairs) $ \ids ->
        withArray (map (CDouble . snd) pairs) $ \values ->
          cSetParams host (fromIntegral (length pairs)) ids values
      liftIO $ forM pairs $ \(ident, requested) -> do
        actual <- currentValue host ident
        pure (object ["id" .= ident, "requested" .= requested, "value" .= actual])

validateParameter :: Map.Map Word32 Parameter -> (Word32, Double) -> [DomainError]
validateParameter catalog (ident, value) = case Map.lookup ident catalog of
  Nothing -> failure "unknown-parameter" "Use clap probe to find valid parameter IDs."
  Just p
    | hasFlag (parameterFlags p) #{const CLAP_PARAM_IS_READONLY} ->
        failure "read-only" "The plugin exposes this parameter for reading only."
    | value < parameterMin p || value > parameterMax p ->
        failure "out-of-range" ("Allowed plain range is " <> shown (parameterMin p) <>
            " to " <> shown (parameterMax p) <> ".")
    | hasFlag (parameterFlags p) #{const CLAP_PARAM_IS_STEPPED} &&
        value /= fromInteger (truncate value) ->
        failure "stepped" "This parameter requires an integer plain value."
    | otherwise -> []
  where failure = problem (paramPath ident)

paramPath :: Word32 -> Text
paramPath ident = "clap.parameters." <> shown ident

hasState, hasRenderMode, needsRealtime :: Ptr Host -> PluginIO Bool
hasState = fmap (/= 0) . liftIO . cHasState
hasRenderMode = fmap (/= 0) . liftIO . cHasRender
needsRealtime = fmap (/= 0) . liftIO . cNeedsRealtime

loadState :: Ptr Host -> BS.ByteString -> PluginIO ()
loadState host bytes = check $ BS.useAsCStringLen bytes $ \(source, size) ->
  cLoadState host (castPtr source) (fromIntegral size)

saveState :: Ptr Host -> PluginIO BS.ByteString
saveState host = ExceptT $ do
  bytes <- mallocForeignPtrBytes stateCapacity
  withForeignPtr bytes $ \destination -> alloca $ \written -> runExceptT $ do
    check (cSaveState host destination (fromIntegral stateCapacity) written)
    size <- liftIO (peek written)
    liftIO (BS.packCStringLen (castPtr destination, fromIntegral size))

begin :: Ptr Host -> Int -> PluginIO Int
begin host rate = ExceptT $ alloca $ \latency -> runExceptT $ do
  check (cBegin host (fromIntegral rate) latency)
  fromIntegral <$> liftIO (peek latency)

processBlock :: Ptr Host -> Int -> Int -> Int -> Ptr Float -> Ptr Float -> PluginIO ()
processBlock host position frames inputFrames input output =
  check (cProcess host (fromIntegral position) (fromIntegral frames) (fromIntegral inputFrames) input output)

finish :: Ptr Host -> PluginIO ()
finish = check . cFinish

reportedTail :: Ptr Host -> PluginIO (Maybe Word32)
reportedTail host = liftIO $ alloca $ \out -> do
  supported <- cTail host out
  if supported /= 0 then Just <$> peek out else pure Nothing

publish :: FilePath -> FilePath -> PluginIO ()
publish source destination = do
  errorNumber <- liftIO $ withCWString source $ \wideSource ->
    withCWString destination (cPublish wideSource)
  when (errorNumber /= 0) $ throwE $
    if errorNumber == 80 || errorNumber == 183
      then problem "output" "exists" "Output already exists. Choose a new path."
      else problem "output" "publish" ("Could not publish the staged file. Windows error " <> shown errorNumber <> ".")

items :: Text -> IO Word32 -> (Word32 -> PluginIO a) -> PluginIO [a]
items path count action = do
  size <- liftIO count
  when (size > #{const AYA_CLAP_MAX_ITEMS}) $
    throwE (problem path "capacity" "Plugin reported more than 4096 items.")
  traverse action (take (fromIntegral size) [0..])

readText :: CString -> IO Text
readText pointer
  | pointer == nullPtr = pure ""
  | otherwise = UTF8.decodeUtf8With lenientDecode . BS.pack <$> bytes 0
  where
    bytes :: Int -> IO [Word8]
    bytes offset
      | offset >= 4096 = pure []
      | otherwise = do
          char <- peekElemOff (castPtr pointer) offset
          if char == 0 then pure [] else (char :) <$> bytes (offset + 1)

readFixedText :: Int -> Ptr CChar -> IO Text
readFixedText size pointer =
  UTF8.decodeUtf8With lenientDecode . BS.takeWhile (/= 0) <$> BS.packCStringLen (pointer, size)

hasFlag :: Word32 -> Word32 -> Bool
hasFlag flags flag = flags .&. flag /= 0

finite :: Double -> Bool
finite value = not (isNaN value || isInfinite value)

shown :: Show a => a -> Text
shown = Text.pack . show

check :: IO CInt -> PluginIO ()
check action = do
  result <- liftIO action
  when (result /= 0) (throwE (nativeError result 0))

nativeError :: CInt -> Word32 -> [DomainError]
nativeError result systemError = case result of
  #{const AYA_CLAP_ALLOC} -> err "allocation" "Could not allocate CLAP host resources."
  #{const AYA_CLAP_LOAD} -> err "load-library" ("Windows could not load the selected x64 CLAP library or one of its dependencies. Error " <> shown systemError <> ".")
  #{const AYA_CLAP_ENTRY} -> err "entry" "The library does not expose a complete clap_entry."
  #{const AYA_CLAP_ABI} -> err "version" "Aya supports the CLAP 1.x ABI."
  #{const AYA_CLAP_ENTRY_INIT} -> err "entry-init" "The library rejected initialization."
  #{const AYA_CLAP_FACTORY} -> err "factory" "The library did not provide a complete CLAP plugin factory."
  #{const AYA_CLAP_COUNT} -> err "capacity" "The factory reported more than 4096 plugins."
  #{const AYA_CLAP_ID} -> err "plugin-id" "Choose a unique plugin ID shown by clap list."
  #{const AYA_CLAP_INSTANCE} -> err "instantiate" "The factory did not create a complete instance of the selected plugin."
  #{const AYA_CLAP_INIT} -> err "init" "The plugin rejected instance initialization."
  #{const AYA_CLAP_CALLBACKS} -> err "callbacks" "The plugin repeatedly requested immediate callbacks."
  #{const AYA_CLAP_PORTS} -> err "audio-ports" "The plugin did not provide valid audio port information."
  #{const AYA_CLAP_PARAMS} -> err "parameters" "The plugin did not provide valid parameter information."
  #{const AYA_CLAP_STATE_UNSUPPORTED} -> err "state-unsupported" "This plugin has no CLAP state save/load extension."
  #{const AYA_CLAP_STATE_LOAD} -> err "state-load" "The plugin rejected the supplied state."
  #{const AYA_CLAP_STATE_SAVE} -> err "state-save" "The plugin could not save its state."
  #{const AYA_CLAP_STATE_CAPACITY} -> err "state-capacity" "Plugin state exceeded 16 MiB."
  #{const AYA_CLAP_REALTIME} -> err "realtime-required" "This plugin requires realtime processing."
  #{const AYA_CLAP_RENDER_MODE} -> err "offline-mode" "The plugin rejected CLAP offline render mode."
  #{const AYA_CLAP_ACTIVATE} -> err "activate" "The plugin could not activate at the input WAV sample rate."
  #{const AYA_CLAP_START} -> err "start" "The plugin could not start processing."
  #{const AYA_CLAP_PROCESS} -> err "process" "The plugin returned a processing error or invalid processing status."
  #{const AYA_CLAP_RESTART} -> err "restart" "The plugin requested a restart while active. Aya requires a fixed configuration for one render."
  _ -> err "native" ("Unexpected CLAP host status " <> shown result <> ".")
  where err = problem "clap.plugin"
