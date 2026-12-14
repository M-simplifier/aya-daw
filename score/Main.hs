{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import qualified Audition
import qualified FieldCommand
import qualified Aya.Weave as Weave
import qualified Aya.Audio as Audio
import qualified Aya.Analysis as Analysis
import Aya.Compile (Compilation, compiledProject, compiledResolved, compiledTimeline, compiledBusIds, resolvedNotes)
import qualified Aya.Conductor as Clock
import qualified Aya.Edit as Edit
import Aya.EnginePlan (assetFromWave)
import qualified Aya.Export as Export
import qualified Aya.Loop as Loop
import qualified Aya.Mix as Mix
import qualified Aya.Performance as Performance
import qualified Aya.Plugin.Clap as Clap
import Aya.Project
import qualified Aya.Session as Session
import Control.Monad (when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Data.Aeson (FromJSON, Value, eitherDecodeStrict', encode, object, toJSON, (.=))
import Data.Aeson.Types (parseEither)
import Data.Bifunctor (first)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.Text (Text)
import qualified Data.Text as Text
import Data.Version (showVersion)
import qualified Paths_aya as Build
import qualified Mcp
import Score
import System.Directory (canonicalizePath, createDirectoryIfMissing, renameFile)
import System.Environment (getArgs)
import System.Exit (ExitCode(..), exitWith)
import System.FilePath ((</>), equalFilePath, takeDirectory)
import System.IO (Handle, IOMode(ReadMode), hFileSize, stderr, stdout, withBinaryFile)
import System.IO.Error (tryIOError)
import System.IO.Temp (withTempDirectory)

type CommandIO = ExceptT [DomainError] IO

main :: IO ()
main = do
  arguments <- getArgs
  case arguments of
    [] -> putStr usage
    ["help"] -> putStr usage
    ["--help"] -> putStr usage
    ["--version"] -> putStrLn (showVersion Build.version)
    ["schema"] -> printJSON stdout scoreSchema
    ["schema", topic] -> case lookup topic schemas of
      Nothing -> printFailure 2 (problem "topic" "unknown-schema" "Choose a schema listed by aya-score help.")
      Just schema -> printJSON stdout schema
    ["capabilities"] -> printJSON stdout capabilities
    ["build", input, output] -> run (build input output)
    ["inspect", input] -> run (inspect input)
    ["mixer", input] -> run (Mix.mixerJSON . projectMixer . compiledProject . fst <$> loadProject input)
    ["conductor", input] -> run (toJSON . projectConductor . compiledProject . fst <$> loadProject input)
    ["mixer", input, path, output] -> run $ reviseSection input path output $ do
      value <- readJSON "mixer" mebibyte path
      case parseEither Mix.parseMixer value of
        Left msg -> throwE (problem "mixer" "parse" (Text.pack msg))
        Right mixer -> pure (\p -> p { projectMixer = mixer })
    ["conductor", input, path, output] -> run $ reviseSection input path output $ do
      conductor <- readJSON "conductor" (4 * mebibyte) path
      pure (\p -> p { projectConductor = conductor })
    ["render", input, output] -> run (render input output)
    ["contour", input] -> run (contour input)
    ["query", input, scope] -> run (query input scope)
    ["propose", input, request] -> run (propose input request)
    ["merge", input, request] -> run (snd <$> editWith Edit.merge input request)
    ["apply", input, request, out] -> run (writeEdit Edit.apply input request out)
    ["weave", input, request, out] -> run (writeEdit Weave.weave input request out)
    ["audition", input, request, out] -> run $ do
      settings <- readJSON "audition" mebibyte request
      prepared <- loadProject input
      ExceptT (Audition.audition out prepared settings)
    "field":args -> FieldCommand.run args
    ["preview", input, request, settings, out] -> run (preview input request settings out)
    ["perform", input, rules, events, out] -> run (perform input rules events out)
    ["export", input, settings, out] -> run (loadProject input >>= export settings out)
    ["loop", input, request] -> run $ do
      settings <- readJSON "loop" mebibyte request
      (compilation, plan) <- loadProject input
      Loop.loopReport <$> liftValidation (Loop.planLoop compilation plan settings)
    ["loop", input, request, out] -> run $ do
      settings <- readJSON "loop" mebibyte request
      (compilation, plan) <- loadProject input
      ExceptT (Loop.loopBundle out compilation plan settings)
    ["analyze", input] -> run (analyze input Nothing)
    ["analyze", input, reference] -> run (analyze input (Just reference))
    ["master", input, settings, out] -> run (master input settings out)
    ["mcp", input, workspace] -> Mcp.serve input workspace >>= either (printFailure 1) pure
    ["clap", "help"] -> putStr (unlines Clap.clapHelp)
    "clap":args -> run (ExceptT (Clap.clapCommand args))
    _ -> printFailure 2 (problem "command" "usage" "Run aya-score help for command syntax.")
  where
    run action = runExceptT action >>= either (printFailure 1) (printJSON stdout)

usage :: String
usage = unlines
  [ "Aya score tools"
  , "  aya-score --version                      Show the application version"
  , "  aya-score schema                         Show score v1 fields and an example as JSON"
  , "  aya-score build SCORE.json OUTPUT.aya     Build an editable Aya project"
  , "  aya-score inspect PROJECT.aya            Validate the project and count its notes"
  , "  aya-score render PROJECT.aya OUTPUT.wav   Render the complete mix using Aya audio"
  , "  aya-score contour INPUT.json              Choose a melody from per-note pitch candidates"
  , ""
  , "  aya-score capabilities                    List tools and units as JSON"
  , "  aya-score schema score|mixer|conductor|edit|perform|export|master|audition|weave|loop"
  , "  aya-score mixer PROJECT.aya [MIXER.json OUT.aya]"
  , "  aya-score conductor PROJECT.aya [CONDUCTOR.json OUT.aya]"
  , "  aya-score query PROJECT.aya SCOPE.json"
  , "  aya-score propose PROJECT.aya EDIT.json"
  , "  aya-score preview PROJECT.aya EDIT.json EXPORT.json NEW_DIR"
  , "  aya-score merge PROJECT.aya MERGE.json"
  , "  aya-score weave PROJECT.aya PARTS.json OUT.aya"
  , "  aya-score audition PROJECT.aya REQUEST.json NEW_DIR"
  , "  aya-score loop PROJECT.aya REQUEST.json [NEW_DIR]  Plan or write aligned PCM16 loops"
  , "  aya-score field render INPUT.json OUTPUT.wav [GROUP]"
  , "  aya-score field help"
  , "  aya-score apply PROJECT.aya PROPOSAL.json OUT.aya"
  , "  aya-score perform BASE.aya RULES.json EVENTS.json OUT.aya"
  , "  aya-score export PROJECT.aya EXPORT.json NEW_DIR"
  , "  aya-score analyze INPUT.wav [REFERENCE.wav]"
  , "  aya-score master INPUT.wav MASTER.json OUT.wav"
  , "  aya-score mcp PROJECT.aya NEW_WORK_DIR    Serve an isolated editing session via stdio"
  , "  aya-score clap help                       Use a trusted CLAP effect offline"
  , ""
  , "Write a proposal to a JSON file and pass it to apply. Export writes a new directory."
  ]

schemas :: [(String,Value)]
schemas =
  [ ("score",scoreSchema), ("edit",Edit.editSchema), ("perform",Performance.performSchema)
  , ("weave", Weave.weaveSchema), ("audition", Audition.auditionSchema)
  , ("mixer", Mix.mixerSchema), ("conductor", Clock.conductorSchema)
  , ("export",Export.exportSchema), ("loop",Loop.loopSchema), ("master",Analysis.masterRequestSchema) ]

capabilities :: Value
capabilities = object
  [ "version" .= showVersion Build.version, "schemas" .= map fst schemas
  , "commands" .= [drop 12 line | line <- lines usage, take 12 line == "  aya-score "]
  , "audio" .= object ["sampleRate" .= Audio.sampleRate, "channels" .= (2 :: Int)]
  , "musicalTime" .= ("zero-based quarter notes, half-open ranges" :: Text)
  , "instruments" .= map fst instrumentNames
  , "project" .= object ["version" .= (1 :: Int), "optional" .=
      (["mixer","conductor","silenceFrame","clips[].edits"] :: [Text])]
  , "errors" .= ("stderr JSON {errors:[{path,code,message}],truncated}, non-zero exit" :: Text)
  ]

build :: FilePath -> FilePath -> CommandIO Value
build input output = do
  Score shell assetSources <- readJSON "score" (16 * mebibyte) input
  let assetPaths = [(source, takeDirectory input </> sourceFile source) | source <- assetSources]
  ensureDistinct output (input : map snd assetPaths)
  assets <- loadAssets 180000000 [] assetPaths
  (compilation, plan) <- liftValidation (Session.prepare shell {projectAssets = assets})
  saveProject output compilation
  pure (projectSummary output compilation plan)

saveProject :: FilePath -> Compilation -> CommandIO ()
saveProject output compilation = withOutput output $ \staged ->
  fileIO "output" (LBS.writeFile staged (encode (ProjectFile (compiledProject compilation))))

-- Read the entire source locally. Only the selected section crosses the
-- command boundary. Validate all dependent timings/routes before publishing.
reviseSection :: FilePath -> FilePath -> FilePath -> CommandIO (Project -> Project) -> CommandIO Value
reviseSection input path output replacement = do
  ensureDistinct output [input,path]
  source <- readProject input
  change <- replacement
  (compilation,plan) <- liftValidation (Session.prepare (change source))
  saveProject output compilation
  pure (projectSummary output compilation plan)

inspect :: FilePath -> CommandIO Value
inspect input = do
  (compilation, plan) <- loadProject input
  pure (projectSummary input compilation plan)

contour :: FilePath -> CommandIO Value
contour input = do
  phrases <- readJSON "contour" mebibyte input
  pure $ object ["phrases" .= solveContour phrases]

render :: FilePath -> FilePath -> CommandIO Value
render input output = do
  ensureDistinct output [input]
  (_, plan) <- loadProject input
  report <- withOutput output $ \staged -> do
    result <- liftIO (Audio.renderWav staged plan Nothing)
    case result of
      Left (Audio.AudioError message) -> throwE (problem "output" "render" message)
      Right value -> pure value
  pure $ object
    [ "file" .= output, "sampleRate" .= Audio.sampleRate, "channels" .= (2 :: Int), "bitsPerSample" .= (24 :: Int)
    , "frames" .= Audio.renderFrames report, "duration" .= Audio.renderDuration report
    , "peak" .= Audio.renderPeak report, "clippedSamples" .= Audio.renderClippedSamples report
    ]

readProject :: FilePath -> CommandIO Project
readProject input = do
  ProjectFile project <- readJSON "project" (192 * mebibyte) input
  pure project

loadProject :: FilePath -> CommandIO Session.Prepared
loadProject input = readProject input >>= liftValidation . Session.prepare

query :: FilePath -> FilePath -> CommandIO Value
query input path = do
  project <- readProject input
  scope <- readJSON "scope" mebibyte path
  liftValidation (Edit.query project scope)

editWith :: (Project -> Value -> Either [DomainError] (Compilation, Value))
         -> FilePath -> FilePath -> CommandIO (Session.Prepared, Value)
editWith edit input path = do
  project <- readProject input
  request <- readJSON "edit" (16 * mebibyte) path
  liftValidation (Session.prepareEdit edit project request)

propose :: FilePath -> FilePath -> CommandIO Value
propose input path = snd <$> editWith Edit.propose input path

writeEdit :: (Project -> Value -> Either [DomainError] (Compilation, Value))
          -> FilePath -> FilePath -> FilePath -> CommandIO Value
writeEdit transform input path output = do
  ensureDistinct output [input,path]
  ((compilation,plan),report) <- editWith transform input path
  saveProject output compilation
  pure (object ["summary" .= projectSummary output compilation plan, "report" .= report])

preview :: FilePath -> FilePath -> FilePath -> FilePath -> CommandIO Value
preview input path settings output = do
  (prepared,report) <- editWith Edit.propose input path
  manifest <- export settings output prepared
  pure (object ["manifest" .= manifest, "proposal" .= report])

perform :: FilePath -> FilePath -> FilePath -> FilePath -> CommandIO Value
perform input rulesPath eventsPath output = do
  ensureDistinct output [input,rulesPath,eventsPath]
  project <- readProject input
  rules <- readJSON "rules" (4 * mebibyte) rulesPath
  events <- readJSON "events" (16 * mebibyte) eventsPath
  ((compilation,plan),report) <- liftValidation (Session.preparePerformance project rules events)
  saveProject output compilation
  pure (object ["summary" .= projectSummary output compilation plan, "report" .= report])

export :: FilePath -> FilePath -> Session.Prepared -> CommandIO Value
export settings output (compilation,plan) = do
  request <- readJSON "export" mebibyte settings
  fileIO "output" (Export.exportBundle output compilation plan request) >>= liftValidation

readAudio :: FilePath -> CommandIO Audio.PCM
readAudio path = fileIO "audio" (Analysis.readAnalysisWave path) >>= analysisResult

analysisResult :: Either Analysis.AnalysisError a -> CommandIO a
analysisResult = liftValidation . first Analysis.analysisErrors

analyze :: FilePath -> Maybe FilePath -> CommandIO Value
analyze input reference = do
  pcm <- readAudio input
  background <- traverse readAudio reference
  toJSON <$> analysisResult (Analysis.analyzeWave pcm background)

master :: FilePath -> FilePath -> FilePath -> CommandIO Value
master input settings output = do
  ensureDistinct output [input,settings]
  request <- readJSON "master" mebibyte settings
  pcm <- readAudio input
  report <- fileIO "output" (Analysis.masterWave request pcm output)
  toJSON <$> analysisResult report

projectSummary :: FilePath -> Compilation -> Audio.AudioPlan -> Value
projectSummary path compilation plan = object
  [ "file" .= path, "id" .= projectId project, "title" .= projectName project
  , "tempo" .= projectTempo project, "beatsPerBar" .= meter
  , "bars" .= (beats lengthBeats / fromIntegral meter), "lengthBeats" .= lengthBeats
  , "duration" .= (fromIntegral (Audio.planLengthFrames plan) / fromIntegral Audio.sampleRate :: Double)
  , "tracks" .= length tracks, "patterns" .= length patterns
  , "clips" .= length (projectClips project), "assets" .= length (projectAssets project)
  , "authoredNotes" .= sum (map (length . patternNotes) patterns)
  , "resolvedNotes" .= length (resolvedNotes (compiledResolved compilation))
  , "trackDetails" .= map trackDetails tracks
  , "lengthFrames" .= Audio.planLengthFrames plan, "sampleRate" .= Audio.sampleRate
  , "buses" .= compiledBusIds compilation, "silenceFrame" .= projectSilenceFrame project
  , "tempos" .= [object ["beat" .= Clock.timeRationalJSON b, "bpm" .= Clock.timeRationalJSON bpm]
                  | (b,bpm) <- Clock.timelineTempos timeline]
  , "markers" .= [object ["name" .= Clock.resolvedMarkerName m, "frame" .= Clock.resolvedMarkerFrame m
                          , "beat" .= Clock.timeRationalJSON (Clock.resolvedMarkerBeat m)
                          , "seconds" .= Clock.timeRationalJSON (Clock.resolvedMarkerSeconds m)]
                  | m <- Clock.timelineMarkers timeline]
  ]
  where
    project = compiledProject compilation
    timeline = compiledTimeline compilation
    meter = projectBeatsPerBar project
    lengthBeats = projectLengthBeats project
    tracks = projectTracks project
    patterns = projectPatterns project
    trackDetails track = object
      [ "id" .= trackId track, "name" .= trackName track, "instrument" .= trackInstrument track
      , "gain" .= trackGain track, "pan" .= trackPan track, "asset" .= trackAssetId track
      ]

loadAssets :: Int -> [Asset] -> [(AssetSource, FilePath)] -> CommandIO [Asset]
loadAssets _ loaded [] = pure (reverse loaded)
loadAssets remaining loaded ((source, path):rest) = do
  let field = "assets." <> unId (sourceId source) <> ".file"
  bytes <- readBounded field (3 * (remaining `div` 4)) path
  asset <- liftValidation $ case assetFromWave (sourceId source) (sourceName source) bytes of
    Left errors -> Left [err {errorPath = field} | err <- errors]
    Right value -> Right value
  let encodedSize = 4 * ((BS.length bytes + 2) `div` 3)
  loadAssets (remaining - encodedSize) (asset : loaded) rest

readJSON :: FromJSON a => Text -> Int -> FilePath -> CommandIO a
readJSON field limit path = do
  bytes <- readBounded field limit path
  let json = maybe bytes id (BS.stripPrefix "\239\187\191" bytes)
  case eitherDecodeStrict' json of
    Left message -> throwE (problem field "parse" (Text.pack message))
    Right value -> pure value

readBounded :: Text -> Int -> FilePath -> CommandIO BS.ByteString
readBounded field limit path = do
  result <- fileIO field $ withBinaryFile path ReadMode $ \handle -> do
    size <- hFileSize handle
    if size > fromIntegral limit then pure (Left oversized) else do
      bytes <- BS.hGet handle (fromInteger size + 1)
      pure $ if fromIntegral (BS.length bytes) == size then Right bytes else Left changed
  liftValidation result
  where
    oversized = problem field "file-capacity" ("File exceeds the available " <> Text.pack (show limit) <> " byte limit")
    changed = problem field "file-changed" "File size changed during the read. Retry after saving it."

ensureDistinct :: FilePath -> [FilePath] -> CommandIO ()
ensureDistinct output inputs = do
  destination <- fileIO "output" (canonicalizePath output)
  resolvedInputs <- traverse (fileIO "input" . canonicalizePath) inputs
  when (any (equalFilePath destination) resolvedInputs) $
    throwE (problem "output" "same-file" "Choose an output path distinct from the input files.")

withOutput :: FilePath -> (FilePath -> CommandIO a) -> CommandIO a
withOutput output write = do
  let parent = takeDirectory output
  fileIO "output" (createDirectoryIfMissing True parent)
  result <- fileIO "output" $ withTempDirectory parent ".aya-score-" $ \temp ->
    runExceptT $ do
      let staged = temp </> "output"
      value <- write staged
      fileIO "output" (renameFile staged output)
      pure value
  liftValidation result

fileIO :: Text -> IO a -> CommandIO a
fileIO field action = ExceptT $ do
  result <- tryIOError action
  pure $ case result of
    Left failure -> Left (problem field "io" (Text.pack (show failure)))
    Right value -> Right value

liftValidation :: Either [DomainError] a -> CommandIO a
liftValidation = either throwE pure

mebibyte :: Int
mebibyte = 1024 * 1024

printJSON :: Handle -> Value -> IO ()
printJSON handle value = LBS.hPut handle (encode value <> "\n")

printFailure :: Int -> [DomainError] -> IO a
printFailure code errors = do
  let limit = 16
      limited = take limit errors
      bound err = err {errorPath = Text.take 240 (errorPath err), errorMessage = Text.take 600 (errorMessage err)}
  printJSON stderr $ object ["errors" .= map bound limited, "truncated" .= not (null (drop limit errors))]
  exitWith (ExitFailure code)
