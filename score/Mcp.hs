{-# LANGUAGE OverloadedStrings #-}
module Mcp (serve) where

import qualified Aya.Audio as Audio
import Aya.Compile (compiledBusIds, compiledProject, compiledResolved, compiledTimeline, resolvedNotes)
import qualified Aya.Conductor as Clock
import qualified Aya.Edit as Edit
import qualified Aya.Export as Export
import qualified Aya.Loop as Loop
import qualified Aya.Performance as Performance
import Aya.Project
import qualified Aya.Session as Session
import Control.Exception (mask_)
import Control.Monad (unless, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Data.Aeson
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as Keys
import Data.Aeson.Types (Pair, Parser, parseEither)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Base64 as Base64
import qualified Data.ByteString.Lazy as LBS
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (find)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import qualified Data.Vector as Vector
import Mcp.Protocol (ToolCall, ToolReply(..), serveStdio)
import Score (ProjectFile(..))
import System.Directory (canonicalizePath, createDirectory, createDirectoryIfMissing,
  doesPathExist, makeAbsolute, renameDirectory)
import System.FilePath ((</>), dropTrailingPathSeparator, equalFilePath, isValid, takeDirectory, takeFileName)
import System.IO (IOMode(ReadMode), hFileSize, withBinaryFile)
import System.IO.Error (ioeGetErrorString, isAlreadyExistsError, tryIOError)
import System.IO.Temp (withTempDirectory)
import Text.Printf (printf)

type SessionIO = ExceptT [DomainError] IO

data Workspace = Workspace !FilePath !(IORef OutputLedger)
data OutputLedger = OutputLedger !Int !Integer

data Session = Session
  { workspace :: !Workspace
  , current :: !Session.Prepared
  , sessionRevision :: !Integer
  , nextProposal :: !Integer
  , proposals :: !(Map.Map Text Proposal)
  }

-- Keep the validated score with each proposal. The session only retains a
-- decoded audio plan for the current project, even when it has many assets.
data Proposal = Proposal !Project !Value

serve :: FilePath -> FilePath -> IO (Either [DomainError] ())
serve input destination = runExceptT $ do
  project <- loadProject input
  prepared <- checked (Session.prepare project)
  directory <- openWorkspace destination
  fileIO "stdio" $ serveStdio (map specification tools) findTool runTool
    (Session directory prepared 0 1 Map.empty)

loadProject :: FilePath -> SessionIO Project
loadProject input = do
  sizeAndBytes <- fileIO "project" $ withBinaryFile input ReadMode $ \source -> do
    size <- hFileSize source
    if size > projectLimit then pure Nothing else Just . (size,) <$> BS.hGet source (fromInteger size + 1)
  case sizeAndBytes of
    Nothing -> reject "project" "file-capacity" "The project exceeds 192 MiB."
    Just (size, bytes) -> do
      when (toInteger (BS.length bytes) /= size) $
        reject "project" "file-changed" "The project size changed during startup. Start again after saving it."
      let json = maybe bytes id (BS.stripPrefix "\239\187\191" bytes)
      case eitherDecodeStrict' json of
        Left message -> reject "project" "parse" (Text.pack message)
        Right (ProjectFile project) -> pure project

openWorkspace :: FilePath -> SessionIO Workspace
openWorkspace requested = do
  let base = takeFileName (dropTrailingPathSeparator requested)
  unless (isValid requested && base `notElem` ["", ".", ".."]) $
    reject "workspace" "path" "Give Aya a name for a fresh session directory."
  absolute <- fileIO "workspace" (makeAbsolute requested)
  let parent = takeDirectory (dropTrailingPathSeparator absolute)
  fileIO "workspace" (createDirectoryIfMissing True parent)
  root <- fileIO "workspace" (canonicalizePath parent)
  fresh <- createFresh root base (1 :: Int)
  canonical <- fileIO "workspace" (canonicalizePath fresh)
  Workspace canonical <$> liftIO (newIORef (OutputLedger 1 0))
  where
    createFresh root base ordinal
      | ordinal > 10000 = reject "workspace" "capacity" "Choose a new base name for the work directory."
      | otherwise = do
          let name = if ordinal == 1 then base else base <> "-" <> show ordinal
              directory = root </> name
          result <- liftIO (tryIOError (createDirectory directory))
          case result of
            Right () -> pure directory
            Left issue | isAlreadyExistsError issue -> createFresh root base (ordinal + 1)
            Left issue -> reject "workspace" "io" (Text.pack (ioeGetErrorString issue))

data Tool = Inspect | Schema | Query | Propose | Preview | Apply | Discard | Save | Export | Perform | Merge | LoopTool
  deriving (Eq, Enum, Bounded)

tools :: [Tool]
tools = [minBound .. maxBound]

findTool :: Text -> Maybe Tool
findTool name = find ((== name) . toolName) tools

toolName :: Tool -> Text
toolName tool = case tool of
  Inspect -> "aya_inspect"
  Schema -> "aya_schema"
  Query -> "aya_query"
  Propose -> "aya_propose"
  Preview -> "aya_preview"
  Apply -> "aya_apply"
  Discard -> "aya_discard"
  Save -> "aya_save"
  Export -> "aya_export"
  Perform -> "aya_perform"
  Merge -> "aya_merge"
  LoopTool -> "aya_loop"

data Page = Page !Int !Int
data Section = Tracks | Patterns | Markers | Buses
data Collection = Notes | Clips | Crossing | Omitted | AutomationLanes | ScopeMarkers
data SchemaKind = EditSchema | ExportSchema | PerformanceSchema | LoopSchema

data Command
  = ReadProject !Section !Page
  | ReadSchema !SchemaKind
  | ReadScope !Value !Collection !Page !(Maybe Text)
  | MakeProposal !Value
  | MergeProposals ![Text]
  | RenderPreview !Export.ExportRequest !(Maybe Text) !Bool
  | CommitProposal !Text
  | DiscardProposal !Text
  | SaveProject
  | RenderLoop !Loop.LoopRequest !Bool
  | ExportProject !Export.ExportRequest
  | RenderPerformance !Performance.PerformanceRules !Performance.PerformanceEvents !Export.ExportRequest

parseCommand :: Tool -> Object -> Parser Command
parseCommand tool args = do
  let (_, _, properties) = toolSchema tool
  forUnknown (filter (`notElem` map fst properties) (Keys.keys args))
  case tool of
    Inspect -> ReadProject <$> choice "section" "tracks" sections <*> parsePage
    Schema -> ReadSchema <$> choice "kind" "edit" schemas
    Query -> ReadScope <$> args .: "scope" <*> choice "collection" "notes" collections
      <*> parsePage <*> args .:! "proposalId"
    Propose -> MakeProposal <$> args .: "request"
    Merge -> do
      ids <- args .: "proposalIds"
      unless (length ids >= 2 && length ids <= 6 && Set.size (Set.fromList ids) == length ids) $
        fail "Use two to six distinct proposal IDs."
      pure (MergeProposals ids)
    Preview -> do
      range <- args .: "range" :: Parser Object
      request <- parseJSON (object ["mode" .= String "range", "format" .= String "pcm16", "range" .= range])
      RenderPreview request <$> args .:! "proposalId" <*> (args .:! "inlineAudio" .!= False)
    Apply -> CommitProposal <$> args .: "proposalId"
    Discard -> DiscardProposal <$> args .: "proposalId"
    Save -> pure SaveProject
    LoopTool -> RenderLoop <$> args .: "request" <*> args .:! "planOnly" .!= False
    Export -> ExportProject <$> parseExport
    Perform -> RenderPerformance <$> args .: "rules" <*> args .: "events" <*> parseExport
  where
    choice key fallback choices = do
      name <- args .:! key .!= fallback
      maybe (fail ("Unknown " <> Key.toString key)) pure (lookup name choices)
    parseExport = args .:! "request" .!= Export.defaultExport
    parsePage = do
      offset <- args .:! "offset" .!= 0
      limit <- args .:! "limit" .!= 16
      unless (offset >= 0 && offset <= 131072 && limit >= 1 && limit <= 32) $
        fail "Use offset 0 to 131072 and limit 1 to 32"
      pure (Page offset limit)
    forUnknown [] = pure ()
    forUnknown (key:_) = fail ("Unexpected argument " <> Key.toString key)

sections :: [(Text, Section)]
sections = [("tracks", Tracks), ("patterns", Patterns), ("markers", Markers), ("buses", Buses)]

collections :: [(Text, Collection)]
collections = [("notes", Notes), ("clips", Clips), ("crossing", Crossing), ("omitted", Omitted),
  ("automation", AutomationLanes), ("markers", ScopeMarkers)]

schemas :: [(Text, SchemaKind)]
schemas = [("edit", EditSchema), ("export", ExportSchema), ("performance", PerformanceSchema), ("loop", LoopSchema)]

collectionKey :: Collection -> Key
collectionKey collection = case collection of
  Notes -> "notes"
  Clips -> "clips"
  Crossing -> "crossing"
  Omitted -> "omitted"
  AutomationLanes -> "automation"
  ScopeMarkers -> "markers"

runTool :: ToolCall Session Tool
runTool session tool arguments = case parseEither (parseCommand tool) arguments of
  Left issue -> pure (session, failed (problem "arguments" "parse" (Text.pack issue)))
  Right command -> do
    result <- runExceptT (execute session command)
    case result of
      Left errors -> pure (session, failed errors)
      Right (session', structured, media)
        | LBS.length (encode structured) > 128 * 1024 -> pure (session, failed (problem "result" "capacity"
            "Use a smaller time range, fewer items per page, or fewer export targets."))
        | otherwise -> pure (session', ToolReply structured media False)

execute :: Session -> Command -> SessionIO (Session, Value, [Value])
execute session command = case command of
  ReadProject section page -> reply session (inspectProject session section page)
  ReadSchema kind -> reply session $ case kind of
    EditSchema -> Edit.editSchema
    ExportSchema -> Export.exportSchema
    PerformanceSchema -> Performance.performSchema
    LoopSchema -> Loop.loopSchema
  ReadScope selection collection page proposalId -> do
    project <- maybe (pure base) (fmap proposalScore . findProposal session) proposalId
    result <- checked (Edit.query project selection)
    let fields = jsonFields result
        parts = [(collectionKey kind, arrayAt (collectionKey kind) fields) | (_, kind) <- collections]
        key = collectionKey collection
        items = arrayAt key fields
        summary = foldr (Keys.delete . fst) fields parts
    reply session $ Object (Keys.union (Keys.fromList
      ([ "sessionRevision" .= sessionRevision session, "proposalId" .= proposalId, "collection" .= Key.toText key
       , "counts" .= Object (Keys.fromList [(k, toJSON (Vector.length xs)) | (k, xs) <- parts]) ] ++ pageFields page items)) summary)
  MakeProposal request -> do
    when (Map.size (proposals session) >= 6) $
      reject "proposal" "capacity" "Apply one of the six pending proposals or use aya_discard before creating another."
    prepared <- checked (Session.prepareEdit Edit.propose base request)
    register [] prepared
  MergeProposals ids -> do
    sources <- traverse (findProposal session) ids
    let request = object ["proposals" .= [stamped | Proposal _ stamped <- sources]]
    prepared <- checked (Session.prepareEdit Edit.merge base request)
    register ids prepared
  RenderPreview request proposalId inline -> do
    candidate <- traverse (\ident -> findProposal session ident >>= checked . Session.prepare . proposalScore) proposalId
    let takes = ("before", current session) : maybe [] (\after -> [("after", after)]) candidate
        maxBytes = if inline then 768 * 1024 else 5 * mebibyte
    sizes <- traverse (estimate request . snd) takes
    when (any (> maxBytes) sizes) $
      reject "range" "preview-capacity" "Use a shorter range (about 4 seconds with inline audio or 27 seconds for local WAV files)."
    (directory, (results, media)) <- publish (workspace session) "preview" (sum sizes) $ \stage -> do
      results <- traverse (\(label, prepared) -> (label,) <$> render (stage </> label) prepared request) takes
      media <- if inline then traverse (audioContent . (\label -> stage </> label </> "master.wav") . fst) takes else pure []
      pure (results, media)
    pure (session, object
      [ "directory" .= directory, "proposalId" .= proposalId, "sessionRevision" .= sessionRevision session
      , "takes" .= [object ["take" .= label, "file" .= (directory </> label </> "master.wav"), "manifest" .= renderSummary manifest]
                    | (label, manifest) <- results] ], media)
  CommitProposal ident -> do
    Proposal _ stamped <- findProposal session ident
    (prepared, report) <- checked (Session.prepareEdit Edit.apply base stamped)
    let next = session {current = prepared, sessionRevision = sessionRevision session + 1, proposals = Map.empty}
    reply next $ proposalSummary ident next report
  DiscardProposal ident -> do
    let next = session {proposals = Map.delete ident (proposals session)}
    reply next (object ["proposalId" .= ident, "sessionRevision" .= sessionRevision session])
  SaveProject -> do
    let encoded = encode (ProjectFile base)
        size = toInteger (LBS.length encoded)
    when (size > projectLimit) $ reject "project" "file-capacity" "This project copy would exceed the 192 MiB load limit."
    (directory, ()) <- publish (workspace session) "save" size $ \stage ->
      fileIO "output" (LBS.writeFile (stage </> "project.aya") encoded)
    reply session (object ["file" .= (directory </> "project.aya"), "sessionRevision" .= sessionRevision session])
  RenderLoop request planOnly -> do
    let (compilation, audioPlan) = current session
    prepared <- checked (Loop.planLoop compilation audioPlan request)
    let size = Loop.loopWaveBytes prepared
        fits = size <= 256 * mebibyte
    if planOnly then reply session $ object
      [ "sessionRevision" .= sessionRevision session, "fitsExportLimit" .= fits
      , "plan" .= renderSummary (Loop.loopReport prepared) ]
    else do
      unless fits $ reject "loop" "capacity" "Use a shorter range or fewer mixes to fit 256 MiB per loop."
      (directory, manifest) <- publish (workspace session) "loop" size $ \stage ->
        ExceptT (Loop.writeLoop (stage </> "audio") prepared)
      reply session (exportResult session directory manifest [])
  ExportProject request -> do
    (directory, manifest) <- publishRender session "export" (current session) request
    reply session (exportResult session directory manifest [])
  RenderPerformance rules events request -> do
    (prepared, report) <- checked (Session.preparePerformance base rules events)
    (directory, manifest) <- publishRender session "performance" prepared request
    reply session $ exportResult session directory manifest
      [ "performance" .= object ["eventCount" .= length (Performance.timedEvents report)
        , "noteCount" .= length (Performance.playedNotes report), "silenceFrame" .= Performance.silenceFrame report
        , "skippedNotes" .= Performance.skippedNotes report, "events" .= take 16 (Performance.timedEvents report)] ]
  where
    base = compiledProject (fst (current session))
    reply next structured = pure (next, structured, [])
    register sources ((compilation, _), report) = do
      let ident = "proposal-" <> shown (nextProposal session)
          fields = jsonFields report
      stamped <- maybe (reject "proposal" "invalid-report" "The edit engine did not return a stamped request.") pure (Keys.lookup "request" fields)
      let retained = foldr Map.delete (proposals session) sources
          next = session {nextProposal = nextProposal session + 1,
            proposals = Map.insert ident (Proposal (compiledProject compilation) stamped) retained}
          summary = proposalSummary ident session report
      reply next $ if null sources then summary else
        Object (Keys.insert "mergedProposalIds" (toJSON sources) (jsonFields summary))

proposalScore :: Proposal -> Project
proposalScore (Proposal project _) = project

findProposal :: Session -> Text -> SessionIO Proposal
findProposal session ident = maybe
  (reject "proposalId" "stale-proposal" (ident <> " is unavailable for the current session revision. Query and propose again.")) pure
  (Map.lookup ident (proposals session))

proposalSummary :: Text -> Session -> Value -> Value
proposalSummary ident session report = Object $ Keys.union fields additions
  where
    raw = jsonFields report
    changes = arrayAt "changes" raw
    fields = Keys.delete "changes" (Keys.delete "request" raw)
    additions = Keys.fromList ["proposalId" .= ident, "sessionRevision" .= sessionRevision session,
      "changes" .= Vector.take 16 changes, "changeCount" .= Vector.length changes]

inspectProject :: Session -> Section -> Page -> Value
inspectProject session section page = object $ pageFields page items ++
  [ "id" .= projectId project, "title" .= projectName project
  , "tempo" .= projectTempo project, "beatsPerBar" .= projectBeatsPerBar project
  , "lengthBeats" .= projectLengthBeats project, "sampleRate" .= Audio.sampleRate
  , "songFrames" .= Audio.planLengthFrames plan, "renderFrames" .= Audio.renderLength plan
  , "loop" .= projectLoop project, "assets" .= length (projectAssets project)
  , "resolvedNotes" .= length (resolvedNotes (compiledResolved compilation))
  , "sessionRevision" .= sessionRevision session, "proposals" .= Map.keys (proposals session)
  ]
  where
    (compilation, plan) = current session
    project = compiledProject compilation
    items = Vector.fromList $ case section of
      Tracks -> map describeTrack (projectTracks project)
      Patterns -> map describePattern (projectPatterns project)
      Markers -> map describeMarker (Clock.timelineMarkers (compiledTimeline compilation))
      Buses -> map (\ident -> object ["id" .= ident]) (compiledBusIds compilation)
    describeTrack track = object ["id" .= trackId track, "name" .= trackName track,
      "instrument" .= trackInstrument track, "gain" .= trackGain track, "pan" .= trackPan track,
      "mute" .= trackMute track, "solo" .= trackSolo track]
    describePattern patternValue = object ["id" .= patternId patternValue, "name" .= patternName patternValue,
      "lengthBeats" .= patternLength patternValue, "authoredNotes" .= length (patternNotes patternValue)]
    describeMarker marker = object ["name" .= Clock.resolvedMarkerName marker,
      "beat" .= beat (Clock.resolvedMarkerBeat marker), "frame" .= Clock.resolvedMarkerFrame marker]

pageFields :: Page -> Vector.Vector Value -> [Pair]
pageFields (Page offset limit) allItems =
  ["items" .= Vector.take limit (Vector.drop offset allItems), "total" .= Vector.length allItems,
    "nextOffset" .= if offset + limit < Vector.length allItems then Just (offset + limit) else Nothing]

jsonFields :: Value -> Object
jsonFields (Object fields) = fields
jsonFields _ = Keys.empty

arrayAt :: Key -> Object -> Vector.Vector Value
arrayAt key fields = case Keys.lookup key fields of
  Just (Array seqValues) -> seqValues
  _ -> Vector.empty

estimate :: Export.ExportRequest -> Session.Prepared -> SessionIO Integer
estimate request (compilation, plan) = snd <$> checked (Export.estimateExport compilation plan request)

render :: FilePath -> Session.Prepared -> Export.ExportRequest -> SessionIO Value
render output (compilation, plan) request = ExceptT (Export.exportBundle output compilation plan request)

publishRender :: Session -> String -> Session.Prepared -> Export.ExportRequest -> SessionIO (FilePath, Value)
publishRender session label prepared request = do
  size <- estimate request prepared
  when (size > 256 * mebibyte) $ reject "export" "capacity" "Use a shorter range or fewer stems to fit 256 MiB per export."
  publish (workspace session) label size $ \stage -> render (stage </> "audio") prepared request

exportResult :: Session -> FilePath -> Value -> [Pair] -> Value
exportResult session directory manifest more = object $ more ++
  [ "directory" .= (directory </> "audio"), "manifestFile" .= (directory </> "audio" </> "manifest.json")
  , "sessionRevision" .= sessionRevision session, "manifest" .= renderSummary manifest ]

renderSummary :: Value -> Value
renderSummary manifest = Object $ summarize "files" "fileCount" 32
  $ summarize "markers" "markerCount" 16 $ summarize "beats" "beatCount" 16
  $ Keys.mapWithKey nested (jsonFields manifest)
  where
    nested "preview" (Object fields) = Object (summarize "points" "pointCount" 16 fields)
    nested "files" (Array files) = Array (Vector.map file files)
    nested _ value = value
    -- A request can repeat 64 long Unicode track IDs across eight states.
    -- The complete mute lists remain in the on-disk manifest.
    file (Object fields) = Object (summarize "mute" "muteCount" 8 fields)
    file value = value
    summarize key count limit fields
      | Keys.member key fields =
          let items = arrayAt key fields
          in Keys.insert count (toJSON (Vector.length items))
             $ Keys.insert key (Array (Vector.take limit items)) fields
      | otherwise = fields

audioContent :: FilePath -> SessionIO Value
audioContent path = do
  bytes <- fileIO "output" $ withBinaryFile path ReadMode $ \handle -> BS.hGet handle (768 * 1024 + 1)
  when (BS.length bytes > 768 * 1024) $ reject "range" "preview-capacity" "Inline WAV exceeds 768 KiB."
  pure $ object ["type" .= String "audio", "mimeType" .= String "audio/wav", "data" .= Text.decodeUtf8 (Base64.encode bytes)]

-- All caller-supplied file paths stop at startup. Publish whole artifacts by
-- rename, so a failed WAV/score write leaves no partially published bundle.
publish :: Workspace -> String -> Integer -> (FilePath -> SessionIO a) -> SessionIO (FilePath, a)
publish (Workspace root ledger) label size build = do
  OutputLedger ordinal written <- liftIO (readIORef ledger)
  when (ordinal > 128 || size + written > 1024 * mebibyte) $
    reject "workspace" "capacity" "This session reached 128 artifacts or 1 GiB. Save your work and start a new session if needed."
  canonical <- fileIO "workspace" (canonicalizePath root)
  unless (equalFilePath root canonical) $ reject "workspace" "moved" "The session directory no longer resolves to its original location."
  result <- fileIO "output" $ withTempDirectory root ".aya-mcp-" $ \temporary -> runExceptT $ do
    let stage = temporary </> "artifact"
    fileIO "output" (createDirectory stage)
    result <- build stage
    fileIO "output" $ mask_ $ do
      destination <- publishAt root label ordinal stage
      writeIORef ledger (OutputLedger (ordinal + 1) (written + size))
      pure (destination, result)
  checked result

publishAt :: FilePath -> String -> Int -> FilePath -> IO FilePath
publishAt root label ordinal stage = seek (0 :: Int)
  where
    seek retries = do
      let suffix = if retries == 0 then "" else "-" <> show retries
          destination = root </> (label <> "-" <> printf "%04d" ordinal <> suffix)
      exists <- doesPathExist destination
      if exists && retries < 100 then seek (retries + 1)
      else if exists then ioError (userError "Could not allocate an unused artifact name")
      else renameDirectory stage destination >> pure destination

fileIO :: Text -> IO a -> SessionIO a
fileIO field action = ExceptT $ do
  result <- tryIOError action
  pure $ case result of
    Left failure -> Left (problem field "io" (Text.pack (ioeGetErrorString failure)))
    Right value -> Right value

checked :: Either [DomainError] a -> SessionIO a
checked = either throwE pure

reject :: Text -> Text -> Text -> SessionIO a
reject field code message = throwE (problem field code message)

failed :: [DomainError] -> ToolReply
failed issues = ToolReply (object ["errors" .= map bound (take 12 issues), "truncated" .= not (null (drop 12 issues))]) [] True
  where bound err = err {errorPath = Text.take 160 (errorPath err), errorCode = Text.take 80 (errorCode err), errorMessage = Text.take 400 (errorMessage err)}

shown :: Show a => a -> Text
shown = Text.pack . show

mebibyte, projectLimit :: Integer
mebibyte = 1024 * 1024
projectLimit = 192 * mebibyte

specification :: Tool -> Value
specification tool = object
  [ "name" .= toolName tool, "description" .= description
  , "inputSchema" .= record required properties
  , "annotations" .= object ["readOnlyHint" .= readOnly, "destructiveHint" .= False,
      "idempotentHint" .= (readOnly || tool == Discard), "openWorldHint" .= False] ]
  where
    readOnly = tool `elem` [Inspect, Schema, Query]
    (description, required, properties) = toolSchema tool

toolSchema :: Tool -> (Text, [Text], [Pair])
toolSchema tool = case tool of
  Inspect -> ("Summarize the current song and list its tracks, source patterns, markers or buses.", [],
    "section" .= options (map fst sections) : pageProperties)
  Schema -> ("Get Aya's edit, export, loop or performance request reference and examples.", [],
    ["kind" .= options (map fst schemas)])
  Query -> ("Inspect a bounded selection; returns resolved note IDs, the edit revision and frame bounds. Choose a collection to page.", ["scope"],
    ["scope" .= scopeObject, "collection" .= options (map fst collections), "proposalId" .= string] ++ pageProperties)
  Propose -> ("Prepare one reversible scoped edit. Returns a proposalId and the first 16 changes. Use aya_schema (edit) for operations.", ["request"],
    ["request" .= record ["scope", "operations"] ["scope" .= scopeObject, "revision" .= string,
      "operations" .= object ["type" .= String "array", "minItems" .= (1 :: Int),
         "items" .= object ["type" .= String "object", "required" .= (["op"] :: [Text])]]]])
  Preview -> ("Render an excerpt of the full mix. With proposalId returns aligned before and after WAVs. Set inlineAudio for short clips in audio-capable clients.", ["range"],
    ["range" .= record ["unit", "start", "end"]
        ["unit" .= options ["beats", "seconds", "frames"], "start" .= number, "end" .= number]
    , "proposalId" .= string, "inlineAudio" .= object ["type" .= String "boolean", "default" .= False]])
  Apply -> ("Apply a reviewed proposal to the in-memory working score. Generates a revision and expires pending proposals.", ["proposalId"], ["proposalId" .= string])
  Discard -> ("Drop a pending proposal and free its slot in this session.", ["proposalId"], ["proposalId" .= string])
  Save -> ("Write the current in-memory score to a new .aya copy in the work directory.", [], [])
  LoopTool -> ("Plan or write synchronized 48 kHz PCM16 mixes with a folded tail and optional weighted preview. Set planOnly to check timing and bytes without writing.", ["request"],
    ["request" .= Loop.loopSchema, "planOnly" .= object ["type" .= String "boolean", "default" .= False]])
  Export -> ("Write the current mix or stems as WAV plus a manifest. Use aya_schema (export) for ranges, loop tails, targets and cues.", [], ["request" .= Export.exportSchema])
  Perform -> ("Replay a deterministic event take and export it using the current score. Use aya_schema (performance) for the rules and events format.", ["rules", "events"],
    ["rules" .= ruleDocument, "events" .= eventDocument, "request" .= Export.exportSchema])
  Merge -> ("Combine independent pending proposals from the current score. Replaces the source IDs with one new ID for audition and possible apply.", ["proposalIds"],
    ["proposalIds" .= object ["type" .= String "array", "items" .= string, "uniqueItems" .= True,
                              "minItems" .= (2 :: Int), "maxItems" .= (6 :: Int)]])
  where
    ruleDocument = record ["version", "rules"] ["version" .= v1, "rules" .= records, "silenceOn" .= string]
    eventDocument = record ["version", "events"] ["version" .= v1, "events" .= records]
    v1 = object ["type" .= String "integer", "const" .= (1 :: Int)]
    records = object ["type" .= String "array", "items" .= object ["type" .= String "object"]]

scopeObject :: Value
scopeObject = record ["trackId"]
  [ "trackId" .= string, "start" .= beatCoordinate, "end" .= beatCoordinate
  , "startBar" .= integer 1 16384, "bars" .= integer 1 16384, "clipId" .= string
  , "noteIds" .= object ["type" .= String "array", "minItems" .= (1 :: Int), "items" .= string]
  , "parameter" .= string ]
  where beatCoordinate = object ["anyOf" .= [number, string],
          "description" .= String "An absolute quarter-note beat. Use a number, or a rational string such as 8/3. Supply both start/end or startBar/bars."]

pageProperties :: [Pair]
pageProperties = ["offset" .= integer 0 131072, "limit" .= integer 1 32]

record :: [Text] -> [Pair] -> Value
record required properties = object ["type" .= String "object", "additionalProperties" .= False,
  "required" .= required, "properties" .= object properties]

options :: [Text] -> Value
options values = object ["type" .= String "string", "enum" .= values]

integer :: Int -> Int -> Value
integer lo hi = object ["type" .= String "integer", "minimum" .= lo, "maximum" .= hi]

string, number :: Value
string = object ["type" .= String "string"]
number = object ["type" .= String "number", "minimum" .= (0 :: Int)]
