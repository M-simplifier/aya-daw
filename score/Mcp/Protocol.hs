{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The MCP stdio envelope. No Aya state or filesystem authority lives here.
module Mcp.Protocol
  ( serveStdio, ToolReply(..), ToolCall
  ) where

import Control.Concurrent (Chan, ThreadId, forkFinally, killThread, newChan, readChan, writeChan)
import Control.Concurrent.MVar
import Control.Exception (Exception, SomeException, bracket, evaluate, mask, onException, throwIO, throwTo)
import Control.Monad (void, when)
import Data.Aeson
import qualified Data.Aeson.KeyMap as Keys
import Data.Aeson.Types (Parser, parseEither)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text.Encoding as Text
import Data.Version (showVersion)
import qualified Paths_aya as Build
import System.IO (hFlush, hSetBinaryMode, stdin, stdout)
import System.Timeout (timeout)

data ToolReply = ToolReply
  { replyData :: Value -- Always an object for legacy clients.
  , replyMedia :: [Value]
  , replyIsError :: Bool
  }

type ToolCall state tool = state -> tool -> Object -> IO (state, ToolReply)

data RpcId = NumberId !Int | StringId !Text deriving (Eq, Ord)

instance FromJSON RpcId where
  parseJSON (String ident) = pure (StringId ident)
  parseJSON value@(Number _) = NumberId <$> parseJSON value
  parseJSON _ = fail "Expected a string or integer id"

instance ToJSON RpcId where
  toJSON (StringId ident) = toJSON ident
  toJSON (NumberId ident) = toJSON ident

data Incoming = Request !RpcId !Text !(Maybe Value) | Notification !Text !(Maybe Value)

instance FromJSON Incoming where
  parseJSON = withObject "JSON-RPC message" $ \fields -> do
    version <- fields .: "jsonrpc"
    when (version /= ("2.0" :: Text)) (fail "Expected JSON-RPC 2.0")
    method <- fields .: "method"
    let params = Keys.lookup "params" fields
    case Keys.lookup "id" fields of
      Nothing -> pure (Notification method params)
      Just ident -> Request <$> parseJSON ident <*> pure method <*> pure params

data RpcError = RpcError !Int !Text !(Maybe Value)

failure :: Int -> Text -> RpcError
failure code message = RpcError code message Nothing

invalidParams :: Text -> RpcError
invalidParams = failure (-32602)

errorResponse :: Maybe RpcId -> RpcError -> Value
errorResponse ident (RpcError code message details) = object
  [ "jsonrpc" .= ("2.0" :: Text), "id" .= ident
  , "error" .= object (["code" .= code, "message" .= message] ++ maybe [] (\d -> ["data" .= d]) details)
  ]

resultResponse :: RpcId -> Object -> Value
resultResponse ident result = object ["jsonrpc" .= ("2.0" :: Text), "id" .= ident, "result" .= result]

data Phase = Opening | Initializing | Legacy | Modern deriving (Eq)

modernVersion :: Text
modernVersion = "2026-07-28"

legacyVersions :: [Text]
legacyVersions = ["2025-11-25", "2025-06-18"]

serverInfo :: Value
serverInfo = object ["name" .= ("aya-score" :: Text), "version" .= showVersion Build.version]

capabilities :: Value
capabilities = object ["tools" .= object []]

instructions :: Text
instructions = "Explore the supplied project with aya_inspect and aya_query. Make scoped proposals, compare short WAV takes with aya_preview, then apply and save a copy. All artifacts go to this session's work directory."

metaVersion :: Key
metaVersion = "io.modelcontextprotocol/protocolVersion"

isModernRequest :: Text -> Object -> Bool
isModernRequest method params = method == "server/discover" || case Keys.lookup "_meta" params of
  Just (Object metadata) -> Keys.member metaVersion metadata
  _ -> False

checkModern :: Object -> Either RpcError ()
checkModern params = case Keys.lookup "_meta" params of
  Just (Object metadata) -> case Keys.lookup metaVersion metadata of
    Just (String version) | version /= modernVersion -> Left (RpcError (-32022) "Unsupported protocol version"
      (Just (object ["supported" .= [modernVersion], "requested" .= version])))
    Just (String _) | Just (Object _) <- Keys.lookup "io.modelcontextprotocol/clientCapabilities" metadata -> Right ()
    _ -> malformed
  _ -> malformed
  where malformed = Left (invalidParams "Expected _meta protocolVersion and clientCapabilities")

parseLegacyVersion :: Object -> Parser Text
parseLegacyVersion params = do
  _ <- params .: "capabilities" :: Parser Object
  info <- params .: "clientInfo"
  _ <- info .: "name" :: Parser Text
  _ <- info .: "version" :: Parser Text
  params .: "protocolVersion"

asParams :: Maybe Value -> Either RpcError Object
asParams Nothing = Right Keys.empty
asParams (Just (Object params)) = Right params
asParams _ = Left (invalidParams "Expected an object in params")

data Operation = Initialize !Text | Discover | Ping | ListTools | CallTool !Text !Object

operation :: Phase -> Text -> Object -> Either RpcError (Phase, Operation)
operation phase method params
  | phase == Modern || (phase == Opening && isModernRequest method params) = do
      checkModern params
      (Modern,) <$> (if method == "server/discover" then pure Discover else normal)
  | method == "ping" = Right (phase, Ping)
  | method == "initialize" && phase == Opening = do
      requested <- parse parseLegacyVersion
      let version = if requested `elem` legacyVersions then requested else "2025-11-25"
      pure (Initializing, Initialize version)
  | phase == Legacy = (Legacy,) <$> normal
  | otherwise = Left (failure (-32002) "The MCP client has not initialized")
  where
    parse parser = either (const (Left (invalidParams "Invalid MCP method parameters"))) Right (parseEither parser params)
    normal = case method of
      "ping" -> Right Ping
      "tools/list" | Keys.member "cursor" params -> Left (invalidParams "This tool list has no further pages")
                   | otherwise -> Right ListTools
      "tools/call" -> parse (\p -> CallTool <$> p .: "name" <*> (p .:! "arguments" .!= Keys.empty))
      _ -> Left (failure (-32601) "Unknown MCP method")

-- Each call gets a short-lived thread so cancelling its request cannot interrupt
-- a later call. The request queue counts cancelled jobs until the worker sees them.
data Job = Queued | Running !ThreadId | Cancelled
data CancelRequest = CancelRequest deriving (Show)
instance Exception CancelRequest

data Input = Work !RpcId !Text !(Maybe Value) | ClientInitialized | EndOfInput
data FrameInput = Line !BS.ByteString | Oversized | Incomplete

type Jobs = MVar (Map.Map RpcId Job)

serveStdio :: [Value] -> (Text -> Maybe tool) -> ToolCall state tool -> state -> IO ()
serveStdio specs findTool call initial = do
  hSetBinaryMode stdin True
  hSetBinaryMode stdout True
  outputLock <- newMVar ()
  let send bytes = withMVar outputLock $ \() -> do
        LBS.hPut stdout (bytes <> "\n")
        hFlush stdout
  queue <- newChan
  jobs <- newMVar Map.empty
  readerError <- newEmptyMVar
  initializationQueued <- newMVar False
  bracket (forkFinally (readInput (send . encode) queue jobs initializationQueued) $ \result -> do
        putMVar readerError result
        writeChan queue EndOfInput)
    killThread (\_ -> work send queue jobs initializationQueued Opening initial)
  takeMVar readerError >>= either throwIO pure
  where
    work send queue jobs initializationQueued phase state = do
      input <- readChan queue
      case input of
        EndOfInput -> pure ()
        ClientInitialized -> do
          modifyMVar_ initializationQueued (const (pure False))
          work send queue jobs initializationQueued (if phase == Initializing then Legacy else phase) state
        Work ident method params -> do
          result <- runJob jobs ident $ do
            (phase', state', response) <- handle phase state ident method params
            -- Force the JSON before committing updated state, including any text fallback.
            let bytes = encode response
            _ <- evaluate (LBS.length bytes)
            pure (phase', state', bytes)
          case result of
            Nothing -> work send queue jobs initializationQueued phase state
            Just (Left _) -> do
              void (send (encode (errorResponse (Just ident) (failure (-32603) "Aya could not complete the request"))))
              work send queue jobs initializationQueued phase state
            Just (Right (phase', state', response)) -> do
              void (send response)
              work send queue jobs initializationQueued phase' state'
    handle phase state ident method params = case asParams params >>= operation phase method of
      Left problem -> pure (phase, state, errorResponse (Just ident) problem)
      Right (phase', action) -> case action of
        Initialize version -> finish
          ["protocolVersion" .= version, "capabilities" .= capabilities, "serverInfo" .= serverInfo, "instructions" .= instructions]
        Discover -> finish ["supportedVersions" .= [modernVersion], "capabilities" .= capabilities, "instructions" .= instructions]
        Ping -> finish []
        ListTools -> finish ["tools" .= specs]
        CallTool name args -> case findTool name of
          Nothing -> pure (phase', state, errorResponse (Just ident) (invalidParams "Unknown tool"))
          Just tool -> do
              result <- timeout (45 * 1000000) (call state tool args)
              let (state', reply) = maybe (state, timeoutReply) id result
              pure (phase', state', respond (toolResult reply))
        where
          finish fields = pure (phase', state, respond fields)
          respond fields = resultResponse ident $ Keys.fromList $ case phase' of
            Modern -> ("resultType", String "complete") : ("_meta", object ["io.modelcontextprotocol/serverInfo" .= serverInfo]) : fields
            _ -> fields

toolResult :: ToolReply -> [(Key, Value)]
toolResult (ToolReply structured media isError) =
  [ "content" .= (object ["type" .= ("text" :: Text), "text" .= text] : media)
  , "structuredContent" .= structured, "isError" .= isError
  ]
  where text = Text.decodeUtf8 (LBS.toStrict (encode structured))

timeoutReply :: ToolReply
timeoutReply = ToolReply (object ["errors" .= [entry], "truncated" .= False]) [] True
  where entry = object ["path" .= String "operation", "code" .= String "timeout",
          "message" .= String "Aya exceeded the 45-second tool limit. Try a smaller range or fewer stems."]

runJob :: Jobs -> RpcId -> IO a -> IO (Maybe (Either SomeException a))
runJob jobs ident action = mask $ \restore -> do
  release <- newEmptyMVar
  result <- newEmptyMVar
  thread <- forkFinally (restore (takeMVar release >> action)) (putMVar result)
  start <- modifyMVar jobs $ \pending -> case Map.lookup ident pending of
    Just Queued -> pure (Map.insert ident (Running thread) pending, True)
    _ -> pure (pending, False)
  if start then putMVar release () else killThread thread
  outcome <- restore (takeMVar result) `onException` killThread thread
  modifyMVar jobs $ \pending ->
    let deliver = case Map.lookup ident pending of Just (Running _) -> Just outcome; _ -> Nothing
    in pure (Map.delete ident pending, deliver)

readInput :: (Value -> IO ()) -> Chan Input -> Jobs -> MVar Bool -> IO ()
readInput send queue jobs initializationQueued = readLines process
  where
    process frame = case parseFrame frame of
      Left problem -> send (errorResponse Nothing problem)
      Right (Notification "notifications/initialized" _) -> modifyMVar_ initializationQueued $ \sent -> do
        when (not sent) (writeChan queue ClientInitialized)
        pure True
      Right (Notification "notifications/cancelled" params) -> case asParams params of
        Right fields | Success ident <- fromJSON (maybe Null id (Keys.lookup "requestId" fields)) -> markCancelled ident
        _ -> pure ()
      Right (Notification _ _) -> pure ()
      Right (Request ident method params) -> do
        accepted <- modifyMVar jobs $ \pending -> if
          | Map.member ident pending -> pure (pending, Left (failure (-32600) "Request id is already in flight"))
          | Map.size pending >= 16 -> pure (pending, Left (failure (-32000) "At most 16 requests may be in flight"))
          | otherwise -> pure (Map.insert ident Queued pending, Right ())
        either (send . errorResponse (Just ident)) (\() -> writeChan queue (Work ident method params)) accepted
    markCancelled ident = do
      running <- modifyMVar jobs $ \pending -> case Map.lookup ident pending of
        Just (Running thread) -> pure (Map.insert ident Cancelled pending, Just thread)
        Just Queued -> pure (Map.insert ident Cancelled pending, Nothing)
        _ -> pure (pending, Nothing)
      mapM_ (\thread -> throwTo thread CancelRequest) running

parseFrame :: FrameInput -> Either RpcError Incoming
parseFrame Oversized = Left (failure (-32700) "Each message is limited to 512 KiB")
parseFrame Incomplete = Left (failure (-32700) "A message must end with a newline")
parseFrame (Line bytes)
  | not (withinDepth bytes) = Left (failure (-32700) "JSON nesting exceeds 48 levels")
  | otherwise = case eitherDecodeStrict' bytes of
      Left _ -> Left (failure (-32700) "Invalid UTF-8 JSON")
      Right value -> case fromJSON value of
        Error _ -> Left (failure (-32600) "Invalid JSON-RPC request")
        Success message -> Right message

-- A bounded line reader. In discard mode it keeps no bytes from an oversized
-- request and resumes at the next newline, even if two messages share one read.
readLines :: (FrameInput -> IO ()) -> IO ()
readLines consume = readChunk (Just (0 :: Int, []))
  where
    readChunk fragments = do
      bytes <- BS.hGetSome stdin 8192
      if BS.null bytes then finish fragments else split fragments bytes
    split fragments bytes = do
      let (piece, remainder) = BS.break (== 10) bytes
          !fragments' = do
            (size, pieces) <- fragments
            let size' = size + BS.length piece
            if size' > 512 * 1024 then Nothing else Just (size', piece : pieces)
      case BS.uncons remainder of
        Nothing -> readChunk fragments'
        Just (_, following) -> do
          consume (maybe Oversized (Line . BS.concat . reverse . snd) fragments')
          if BS.null following then readChunk (Just (0, [])) else split (Just (0, [])) following
    finish Nothing = consume Oversized
    finish (Just (size, _)) = when (size /= 0) (consume Incomplete)

-- This is only a nesting guard; Aeson is the JSON parser. Braces inside quoted
-- strings (including escaped quotes) cannot affect the guard.
data Scan = Outside !Int | InString !Int | Escaped !Int | TooDeep

withinDepth :: BS.ByteString -> Bool
withinDepth bytes = case BS.foldl' step (Outside 0) bytes of TooDeep -> False; _ -> True
  where
    step TooDeep _ = TooDeep
    step (Escaped depth) _ = InString depth
    step (InString depth) 92 = Escaped depth
    step (InString depth) 34 = Outside depth
    step inside@(InString _) _ = inside
    step (Outside depth) 34 = InString depth
    step (Outside depth) c
      | c == 91 || c == 123 = if depth == 48 then TooDeep else Outside (depth + 1)
      | c == 93 || c == 125 = Outside (max 0 (depth - 1))
      | otherwise = Outside depth
