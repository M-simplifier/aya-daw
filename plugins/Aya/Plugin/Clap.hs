{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Aya.Plugin.Clap (clapCommand, clapHelp) where

#if defined(mingw32_HOST_OS) && defined(x86_64_HOST_ARCH)
import Aya.Project (DomainError(..), problem)
import qualified Aya.Plugin.Clap.Native as Native
import Aya.Plugin.Clap.Native (PluginIO, fileIO)
import qualified Aya.Plugin.Clap.Wave as Wave
import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, readMVar)
import Control.Exception (onException, throwIO)
import Control.Monad (unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (runExceptT, throwE)
import Data.Aeson (FromJSON(..), Value(..), eitherDecodeStrict', encode, object, withObject, (.:), (.:?), (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.Char (toLower)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import Data.Word (Word32)
import System.Directory
  ( canonicalizePath, createDirectoryIfMissing, doesFileExist, doesPathExist
  , getCurrentDirectory, makeAbsolute
  )
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.Exit (ExitCode(..), exitSuccess)
import System.FilePath ((</>), equalFilePath, takeDirectory, takeExtension)
import System.IO.Temp (withSystemTempDirectory, withTempDirectory)
import System.Process
  ( CreateProcess(..), StdStream(..), proc, terminateProcess, waitForProcess, withCreateProcess
  )
import System.Timeout (timeout)
import Text.Read (readMaybe)
#else
import Aya.Project (DomainError, problem)
import Data.Aeson (Value)
#endif

clapHelp :: [String]
clapHelp =
  [ "  aya-score clap list PLUGIN.clap [--timeout SECONDS]"
  , "  aya-score clap probe PLUGIN.clap ID [--state-in FILE] [--timeout SECONDS]"
  , "  aya-score clap apply PLUGIN.clap ID INPUT.wav OUTPUT.wav"
  , "      [--state-in FILE] [--param ID=VALUE]... [--tail-frames N] [--pcm24] [--timeout SECONDS]"
  , "  aya-score clap save-state PLUGIN.clap ID OUTPUT.state"
  , "      [--state-in FILE] [--param ID=VALUE]... [--timeout SECONDS]"
  , "  Offline stereo effects on Windows x64. Pass an explicit path to a trusted plugin."
  ]

clapCommand :: [String] -> IO (Either [DomainError] Value)
#if defined(mingw32_HOST_OS) && defined(x86_64_HOST_ARCH)
clapCommand arguments = runExceptT $ case arguments of
  "__worker" : args -> worker args
  _ -> do
    request <- validate (parseCommand arguments)
    resolvePaths request >>= supervise

data Job
  = ListPlugins
  | Probe !Text
  | Apply !Text !FilePath !FilePath
  | SaveState !Text !FilePath

data Options = Options
  { stateInput :: !(Maybe FilePath)
  , paramValues :: !(Map.Map Word32 Double)
  , tailFrames :: !Int
  , encoding :: !Wave.Encoding
  , timeoutSeconds :: !Int
  }

data Request = Request
  { pluginPath :: !FilePath
  , operation :: !Job
  , options :: !Options
  }

parseCommand :: [String] -> Either [DomainError] Request
parseCommand arguments = case arguments of
  "list" : plugin : flags -> request plugin ListPlugins flags
  "probe" : plugin : ident : flags -> withId ident $ \ident' ->
    request plugin (Probe ident') flags
  "apply" : plugin : ident : input : output : flags -> withId ident $ \ident' ->
    request plugin (Apply ident' input output) flags
  "save-state" : plugin : ident : output : flags -> withId ident $ \ident' ->
    request plugin (SaveState ident' output) flags
  _ -> Left (problem "clap" "usage" "Run aya-score clap help for command syntax.")
  where
    request path job flags = Request path job <$> parseOptions job flags
    withId value use
      | null value || length value > 512 =
          Left (problem "clap.pluginId" "plugin-id" "Supply the plugin ID shown by clap list.")
      | otherwise = use (Text.pack value)

parseOptions :: Job -> [String] -> Either [DomainError] Options
parseOptions job = go Set.empty (Options Nothing Map.empty 0 Wave.Float32 120)
  where
    go _ opts [] = Right opts
    go seen opts (flag:rest)
      | flag == "--param" = case rest of
          value:args | canSetParameters -> do
            (ident, requested) <- parseParam value
            let previous = paramValues opts
            when (Map.member ident previous) $
              Left (problem "clap.parameters" "duplicate-id" "Specify each parameter ID once.")
            when (Map.size previous >= 128) $
              Left (problem "clap.parameters" "capacity" "Specify at most 128 parameter values.")
            go seen opts {paramValues = Map.insert ident requested previous} args
          _ -> unsupported flag
      | Set.member flag seen = Left (problem "clap.options" "duplicate-option" ("Repeated option " <> Text.pack flag <> "."))
      | otherwise = case (flag, rest) of
          ("--timeout", value:args) -> do
            seconds <- decimal "clap.timeout" 1 3600 value
            continue opts {timeoutSeconds = seconds} args
          ("--state-in", path:args) | canLoadState -> continue opts {stateInput = Just path} args
          ("--tail-frames", value:args) | isApply -> do
            frames <- decimal "clap.tailFrames" 0 3840000 value
            continue opts {tailFrames = frames} args
          ("--pcm24", args) | isApply -> continue opts {encoding = Wave.PCM24} args
          _ -> unsupported flag
      where continue = go (Set.insert flag seen)
    canLoadState = case job of ListPlugins -> False; _ -> True
    isApply = case job of Apply{} -> True; _ -> False
    canSetParameters = case job of SaveState{} -> True; _ -> isApply
    unsupported flag =
      Left (problem "clap.options" "option" ("Unknown option or missing value: " <> Text.pack flag <> "."))

parseParam :: String -> Either [DomainError] (Word32, Double)
parseParam argument = case break (== '=') argument of
  (ident, '=':value) -> do
    numericId <- decimal "clap.parameters.id" 0 (toInteger (maxBound :: Word32) - 1) ident
    case readMaybe value of
      Just finite | not (isNaN finite || isInfinite finite) -> Right (fromInteger numericId, finite)
      _ -> invalid
  _ -> invalid
  where invalid = Left (problem "clap.parameters" "parameter-value" "Use --param DECIMAL_ID=FINITE_PLAIN_VALUE.")

decimal :: Integral a => Text -> Integer -> Integer -> String -> Either [DomainError] a
decimal field lo hi raw
  | length raw <= 20 && all (\char -> char >= '0' && char <= '9') raw
  , Just value <- readMaybe raw
  , value >= lo && value <= hi
  = Right (fromInteger value)
  | otherwise =
      Left (problem field "range" ("Supply a decimal integer in " <> shown lo <> ".." <> shown hi <> "."))

shown :: Show a => a -> Text
shown = Text.pack . show

validate :: Either [DomainError] a -> PluginIO a
validate = either throwE pure

resolvePaths :: Request -> PluginIO Request
resolvePaths request = do
  plugin <- explicitPlugin (pluginPath request)
  preset <- traverse (fileIO "clap.state" . canonicalizePath) (stateInput (options request))
  job <- case operation request of
    Apply ident input output -> Apply ident <$> fileIO "input" (canonicalizePath input) <*> pure output
    other -> pure other
  pure request {pluginPath = plugin, operation = job, options = (options request) {stateInput = preset}}

explicitPlugin :: FilePath -> PluginIO FilePath
explicitPlugin path = do
  requireExtension path
  absolute <- fileIO "clap.plugin" (canonicalizePath path)
  requireExtension absolute
  exists <- fileIO "clap.plugin" (doesFileExist absolute)
  unless exists (throwE (problem "clap.plugin" "missing-file" "The supplied .clap path is not a file."))
  pure absolute
  where
    requireExtension candidate = unless (map toLower (takeExtension candidate) == ".clap") $
      throwE (problem "clap.plugin" "extension" "Supply an explicit path to a .clap file.")

outputPath :: Job -> Maybe FilePath
outputPath (Apply _ _ path) = Just path
outputPath (SaveState _ path) = Just path
outputPath _ = Nothing

supervise :: Request -> PluginIO Value
supervise request = case outputPath (operation request) of
  Nothing -> withScratch Nothing (runWorker request)
  Just output -> do
    destination <- fileIO "output" (makeAbsolute output)
    exists <- fileIO "output" (doesPathExist destination)
    when exists (throwE (problem "output" "exists" "Output already exists. Choose a new path."))
    let directory = takeDirectory destination
    fileIO "output" (createDirectoryIfMissing True directory)
    withScratch (Just directory) $ \scratch -> do
      report <- runWorker request scratch
      Native.publish (scratch </> payloadName) destination
      pure $ case report of
        Object fields -> Object (KeyMap.insert "file" (String (Text.pack output)) fields)
        value -> value

withScratch :: Maybe FilePath -> (FilePath -> PluginIO a) -> PluginIO a
withScratch parent action = do
  let makeScratch = maybe withSystemTempDirectory withTempDirectory parent
  result <- fileIO "clap.worker" $ makeScratch ".aya-clap-" (runExceptT . action)
  validate result

workerKey :: String
workerKey = "AYA_CLAP_WORKER_DIR"

payloadName, reportName :: FilePath
payloadName = "payload"
reportName = "result.json"

runWorker :: Request -> FilePath -> PluginIO Value
runWorker request directory = do
  scratch <- fileIO "clap.worker" (canonicalizePath directory)
  outcome <- fileIO "clap.worker" $ do
    exe <- getExecutablePath
    environment <- getEnvironment
    let args = "clap" : "__worker" : workerArguments request
        workerEnvironment = (workerKey, scratch) :
          filter ((/= map toLower workerKey) . map toLower . fst) environment
        command = (proc exe args)
          { cwd = Just scratch, env = Just workerEnvironment
          , detach_console = True, close_fds = True, use_process_jobs = True
          , std_in = NoStream, std_out = NoStream, std_err = NoStream
          }
    withCreateProcess command $ \_ _ _ child -> do
      -- A Win32 job wait can block in native code. Time the MVar wait,
      -- so the supervisor can terminate the job without interrupting that call.
      exited <- newEmptyMVar
      void (forkFinally (waitForProcess child) (putMVar exited))
      let stop = do
            terminateProcess child
            void (timeout 5000000 (readMVar exited))
      status <- timeout (timeoutSeconds (options request) * 1000000) (readMVar exited)
        `onException` stop
      case status of
        Nothing -> stop >> pure Nothing
        Just result -> Just <$> either throwIO pure result
  case outcome of
    Nothing -> throwE (problem "clap.worker" "timeout" "The isolated plugin worker exceeded its time limit.")
    Just (ExitFailure status) -> throwE $ problem "clap.worker" "worker-exit"
      ("The isolated plugin worker exited with code " <> shown status <> ".")
    Just ExitSuccess -> do
      bytes <- Wave.readBounded "clap.worker" (16 * 1024 * 1024) (scratch </> reportName)
      case eitherDecodeStrict' bytes of
        Left _ -> throwE (problem "clap.worker" "worker-report" "The worker returned an invalid report.")
        Right (WorkerSuccess result) -> pure result
        Right (WorkerFailure errors) -> throwE errors

workerArguments :: Request -> [String]
workerArguments request = positional <> stateArg <> params <> tailArg <> formatArg
  where
    path = pluginPath request
    opts = options request
    positional = case operation request of
      ListPlugins -> ["list", path]
      Probe ident -> ["probe", path, Text.unpack ident]
      Apply ident input _ -> ["apply", path, Text.unpack ident, input, payloadName]
      SaveState ident _ -> ["save-state", path, Text.unpack ident, payloadName]
    stateArg = maybe [] (\input -> ["--state-in", input]) (stateInput opts)
    params = concatMap (\(ident, value) -> ["--param", show ident <> "=" <> show value])
      (Map.toAscList (paramValues opts))
    tailArg
      | tailFrames opts > 0 = ["--tail-frames", show (tailFrames opts)]
      | otherwise = []
    formatArg
      | encoding opts == Wave.PCM24 = ["--pcm24"]
      | otherwise = []

data WorkerReport = WorkerSuccess !Value | WorkerFailure ![DomainError]

instance FromJSON WorkerReport where
  parseJSON = withObject "CLAP worker report" $ \value -> do
    errors <- value .:? "errors"
    case errors of
      Just entries -> WorkerFailure <$> traverse readError entries
      Nothing -> WorkerSuccess <$> value .: "result"
    where
      readError = withObject "CLAP error" $ \err ->
        DomainError <$> err .: "path" <*> err .: "code" <*> err .: "message"

worker :: [String] -> PluginIO Value
worker arguments = do
  expected <- liftIO (lookupEnv workerKey)
  directory <- fileIO "clap.worker" (getCurrentDirectory >>= canonicalizePath)
  unless (maybe False (equalFilePath directory) expected) $
    throwE (problem "clap.worker" "worker-launch" "Run a public clap command to start a worker.")
  result <- liftIO $ runExceptT $ do
    request <- validate (parseCommand arguments)
    plugin <- explicitPlugin (pluginPath request)
    execute request {pluginPath = plugin}
  fileIO "clap.worker" $ LBS.writeFile reportName $ encode $ case result of
    Left errors -> object ["errors" .= errors]
    Right value -> object ["result" .= value]
  liftIO exitSuccess

execute :: Request -> PluginIO Value
execute request = case operation request of
  ListPlugins -> withPlugin $ \host -> do
    descriptors <- Native.descriptors host
    pure (object ["library" .= pluginPath request, "plugins" .= descriptors])
  Probe ident -> selected ident $ \host plugin _ -> do
    layout@(inputs, outputs) <- Native.ports host
    params <- Native.parameters host
    state <- Native.hasState host
    renderMode <- Native.hasRenderMode host
    realtime <- Native.needsRealtime host
    pure (object
      [ "library" .= pluginPath request, "plugin" .= plugin
      , "inputs" .= inputs, "outputs" .= outputs, "parameters" .= params
      , "stereoEffect" .= Native.stereoEffect layout, "state" .= state
      , "renderMode" .= renderMode, "requiresRealtime" .= realtime
      ])
  Apply ident input _ -> do
    pcm <- Wave.readStereo input
    selected ident $ \host plugin edits -> do
      layout <- Native.ports host
      unless (Native.stereoEffect layout) $
        throwE (problem "clap.plugin" "stereo-effect"
          "Choose a plugin with exactly one stereo audio input and one stereo audio output.")
      audio <- Wave.render host pcm (tailFrames opts) (encoding opts) payloadName
      pure (object
        [ "library" .= pluginPath request, "plugin" .= plugin, "audio" .= audio
        , "parameters" .= edits, "stateLoaded" .= stateLoaded
        ])
  SaveState ident _ -> selected ident $ \host plugin edits -> do
    bytes <- Native.saveState host
    fileIO "output" (BS.writeFile payloadName bytes)
    pure (object
      [ "library" .= pluginPath request, "plugin" .= plugin, "bytes" .= BS.length bytes
      , "parameters" .= edits, "stateLoaded" .= stateLoaded
      ])
  where
    opts = options request
    stateLoaded = maybe False (const True) (stateInput opts)
    withPlugin = Native.withLibrary (pluginPath request)
    selected ident run = do
      state <- traverse (Wave.readBounded "clap.state" Native.stateCapacity) (stateInput opts)
      withPlugin $ \host -> do
        Native.select host ident
        mapM_ (Native.loadState host) state
        edits <- Native.setParameters host (paramValues opts)
        plugin <- Native.describeSelected host
        run host plugin edits
#else
clapCommand _ = pure (Left (problem "clap" "unsupported-platform" "The offline CLAP host requires Windows x64."))
#endif
