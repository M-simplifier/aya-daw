{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Aya.Compile
import Aya.Conductor (Conductor(..), TempoChange(..), emptyConductor)
import qualified Aya.Edit as Edit
import Aya.Project
import Control.Monad (foldM, unless)
import Data.Aeson (Key, Value(..), decode, eitherDecode, encode, object, toJSON, (.=))
import qualified Data.Aeson.KeyMap as Keys
import qualified Data.ByteString.Lazy as BL
import Data.List (find)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as Text
import System.Exit (exitFailure)
import Test.QuickCheck (Args(..), Property, chooseInt, forAll, isSuccess, quickCheckWithResult, shuffle, stdArgs, (===))

type Check = Either [DomainError] Bool

main :: IO ()
main = do
  passed <- traverse run (examples ++ mergeExamples)
  laws <- traverse (quickCheckWithResult stdArgs {maxSuccess=200}) [propIsolatedRepeat, propMerge]
  unless (and passed && all isSuccess laws) exitFailure
  putStrLn ("PASS " ++ show (length passed) ++ " edit checks and 400 generated cases")
  where
    run (label,result) = do
      let ok = result == Right True
      putStrLn (if ok then "PASS " ++ label else "FAIL " ++ label ++ " " ++ show result)
      pure ok

fixture :: Project
fixture = emptyProject
  { projectTempo = 120
  , projectTracks = [defaultTrack (Id "lead") "Lead" Lead,defaultTrack (Id "echo") "Echo" Bell]
  , projectPatterns = [Pattern (Id "phrase") "Theme" 4
      [Note (Id "a") 0.5 1 60 0.8, Note (Id "b") 3 1 64 0.5] Nothing []]
  , projectClips = [primary,Clip (Id "d") (Id "echo") (Id "phrase") 12 8 0 1
                   ,Clip (Id "e") (Id "lead") (Id "phrase") 20 4 0 1] }

primary :: Clip
primary = Clip (Id "c") (Id "lead") (Id "phrase") 0 12 2 0.75

json :: BL.ByteString -> Value
json = fromMaybe Null . decode

field :: Key -> Value -> Value
field k (Object o) = fromMaybe Null (Keys.lookup k o)
field _ _ = Null

put :: Key -> Value -> Value -> Value
put k v (Object o) = Object (Keys.insert k v o)
put _ _ value = value

scope, single, liftNote, rest, restore :: Value
scope = json "{\"trackId\":\"lead\",\"start\":4,\"end\":8}"
single = put "noteIds" (toJSON [Id "c/a/1"]) scope
liftNote = json "{\"op\":\"transpose\",\"semitones\":0.25}"
rest = json "{\"op\":\"delete\"}"
restore = json "{\"op\":\"restore\"}"

request :: Value -> [Value] -> Value
request s steps = object ["scope" .= s, "operations" .= steps]

draft :: Project -> Value -> [Value] -> Either [DomainError] Compilation
draft p s steps = fst <$> Edit.propose p (request s steps)

rejected :: Text -> Either [DomainError] a -> Bool
rejected code (Left errors) = any ((==code) . errorCode) errors
rejected _ _ = False

notes :: Compilation -> [ResolvedNote]
notes = resolvedNotes . compiledResolved

note :: Text -> Compilation -> Maybe ResolvedNote
note ident = find ((==Id ident) . resolvedNoteId) . notes

examples :: [(String,Check)]
examples =
  [ ("one shared pattern, one clip and one occurrence",do
      result <- Edit.query fixture single
      compiled <- compileProject fixture
      pure (field "scope" result == single
        && field "notes" result == toJSON [note "c/a/1" compiled]
        && case field "clips" result of
          Array clips -> length clips == 1 && all (\c -> field "repeatCount" c == Number 3
                                              && field "sharedClipCount" c == Number 3) clips
          _ -> False))
  , ("bar 2 matches [4,8) and resolves IDs after transposition",do
      result <- Edit.query fixture (json "{\"trackId\":\"lead\",\"startBar\":2,\"bars\":1}")
      original <- Edit.query fixture scope
      pure (field "notes" result == field "notes" original && field "start" result == Number 4
            && field "end" result == Number 8))
  , ("a full report and its stamped request replay identically after JSON transport",do
      let raw = request single [liftNote]
      (preview,report) <- Edit.propose fixture raw
      (applied,_) <- Edit.apply fixture (fromMaybe Null (decode (encode report)))
      (again,_) <- Edit.apply fixture (field "request" report)
      pure (preview == applied && applied == again && rejected "missing-revision" (Edit.apply fixture raw)
        && rejected "revision-conflict" (Edit.apply (compiledProject applied) report)
        && rejected "report-conflict" (Edit.apply fixture (put "changes" (toJSON ([]::[Int])) report))))
  , ("selection widening and edits on another track invalidate the preview",do
      (_,report) <- Edit.propose fixture (request single [liftNote])
      let stamped = field "request" report
          alter t = if trackId t == Id "echo" then t {trackPan=0.5} else t
          current = fixture {projectTracks = map alter (projectTracks fixture)}
      pure (rejected "revision-conflict" (Edit.apply fixture (put "scope" scope stamped))
         && rejected "revision-conflict" (Edit.propose current stamped)))
  , ("crossing notes are protected even on delete-all",do
      let half = put "start" (Number 5) scope
      result <- Edit.query fixture half
      original <- compileProject fixture
      changed <- draft fixture half [rest]
      pure (field "crossing" result == toJSON [note "c/a/1" original] &&
            notes changed == filter ((/= Id "c/b/1") . resolvedNoteId) (notes original)))
  , ("one insert, retouch, delete and restore preserve the original source",do
      let add = json "{\"op\":\"insert\",\"start\":5.75,\"duration\":\"1/3\",\"pitch\":65.125,\"velocity\":0.6}"
          selected = put "noteIds" (toJSON [Id "c/+0"]) scope
      added <- draft fixture scope [add]
      changed <- draft (compiledProject added) selected [put "id" (String "c/+0") liftNote]
      removed <- draft (compiledProject changed) selected [rest]
      pure (fmap resolvedPitch (note "c/+0" changed) == Just 65.375
        && fmap resolvedDuration (note "c/+0" changed) == Just (1/3)
        && compiledProject removed == fixture))
  , ("a deleted occurrence can be found and restored after save",do
      deleted <- draft fixture single [rest]
      let saved = compiledProject deleted
      context <- Edit.query saved scope
      revived <- draft saved single [restore]
      pure (note "c/a/1" deleted == Nothing && case field "omitted" context of
        Array xs -> length xs == 1 && compiledProject revived == fixture
                    && eitherDecode (encode saved) == Right saved
        _ -> False))
  , ("operations compose in order and target resolved pitch and velocity",do
      c <- draft fixture single
        [json "{\"op\":\"set\",\"pitch\":66.5,\"velocity\":0.375,\"start\":4.625}"
        ,json "{\"op\":\"invert\",\"pivot\":65}",json "{\"op\":\"quantize\",\"grid\":0.5}"
        ,json "{\"op\":\"velocity\",\"factor\":2}",json "{\"op\":\"gate\",\"factor\":0.5}"]
      pure (case note "c/a/1" c of
        Just n -> resolvedStart n == 4.5 && resolvedPitch n == 63.5 &&
          resolvedVelocity n == 0.75 && resolvedDuration n == 0.5
        _ -> False))
  , ("reverse reflects the gate and stretch is anchored at the range start",do
      c <- draft fixture single [json "{\"op\":\"reverse\"}",json "{\"op\":\"stretch\",\"factor\":0.5}"
                               ,json "{\"op\":\"crescendo\",\"from\":0,\"to\":1}"]
      pure (case note "c/a/1" c of
        Just n -> resolvedStart n == 5.25 && resolvedDuration n == 0.5 && abs (resolvedVelocity n - 0.1875) < 1e-12
        _ -> False))
  , ("unmodified legacy clips encode without edits",
      Right (toJSON primary == json "{\"id\":\"c\",\"trackId\":\"lead\",\"patternId\":\"phrase\",\"start\":0,\"length\":12,\"gain\":0.75,\"transpose\":2}"
      && eitherDecode (encode primary) == Right primary))
  , ("copying a clip remaps its resolved IDs without losing overrides",do
      c <- draft fixture single [liftNote]
      let edited = compiledProject c
          copies = [x {clipId = Id "copy",clipStart=20} | x <- projectClips edited, clipId x == Id "c"]
      copied <- compileProject edited {projectClips = projectClips edited ++ copies}
      pure (fmap resolvedPitch (note "copy/a/1" copied) == Just 62.25 &&
            fmap resolvedStart (note "copy/a/1" copied) == Just 24.5))
  , ("a triplet ending on the clip boundary round-trips exactly",triplet)
  , ("unbounded exact arithmetic cannot create an unreadable project",Right $
      let tiny = json "{\"op\":\"gate\",\"factor\":\"1000000000000000000000000000000000000001/1000000000000000000000000000000000000002\"}"
      in rejected "edit-precision" (draft fixture single (replicate 30 tiny)))
  , ("automation uses frame-linear guard points across a tempo change",ramp)
  , ("an empty edit cannot silently override a track fader",Right $
      rejected "no-change" (draft fixture scope [json "{\"op\":\"automation\",\"parameter\":\"gain\",\"points\":[]}"]))
  , ("an empty lane starts and ends at the track's base value",do
      let selection = put "parameter" (String "pan") scope
          op = json "{\"op\":\"automation\",\"parameter\":\"pan\",\"points\":[{\"beat\":5,\"value\":0.5}]}"
      c <- draft fixture selection [op]
      pure (map trackAutomation (projectTracks (compiledProject c)) ==
          [[Automation Pan [Point 4 0,Point 5 0.5,Point 8 0]],[]]))
  , ("mistyped or null selectors cannot silently widen an edit",Right $
      all (\s -> rejected "edit-format" (draft fixture s [rest]))
       [put "noteId" (String "c/a/1") scope,put "noteIds" (toJSON ([]::[Int])) scope,
        put "clipId" Null scope,put "noteIds" Null scope,put "parameter" Null scope]
      && rejected "edit-format" (draft fixture scope [put "idd" (String "c/a/1") rest])
      && rejected "edit-format" (draft fixture scope [put "id" Null rest]))
  , ("a later invalid operation rejects the entire proposal",Right $
      rejected "scope-violation" (draft fixture single [liftNote,json "{\"op\":\"shift\",\"beats\":3}"])
      && rejected "unknown-note" (draft fixture single [put "id" (String "c/a/0") rest])
      && rejected "velocity-range" (draft fixture single [json "{\"op\":\"set\",\"velocity\":0.8}"])
      && rejected "no-change" (draft fixture single [liftNote,restore]))
  , ("unknown track, nonexistent occurrence and malformed ranges are diagnosed",Right $
      rejected "missing-track" (Edit.query fixture (put "trackId" (String "Lead") scope))
      && rejected "unknown-note" (Edit.query fixture (put "noteIds" (toJSON [Id "a"]) scope))
      && rejected "edit-range" (Edit.query fixture (put "end" (Number 4) scope)))
  , ("notes and lanes cannot escape each other's selectors",Right $
      let op = json "{\"op\":\"automation\",\"parameter\":\"pan\",\"points\":[]}"
      in rejected "scope-violation" (draft fixture single [op])
      && rejected "scope-violation" (draft fixture (put "parameter" (String "pan") scope) [rest])
      && rejected "scope-violation" (draft fixture (put "parameter" (String "gain") scope) [op])
      && rejected "unsupported-parameter" (draft fixture scope [put "parameter" (String "expression") op]))
  , ("automation rejects a leaking endpoint or two points on one frame",Right $
      rejected "automation-anchor" (draft fixture scope
        [json "{\"op\":\"automation\",\"parameter\":\"pan\",\"points\":[{\"beat\":4,\"value\":0.9}]}"])
      && rejected "automation-frames" (draft fixture scope
        [json "{\"op\":\"automation\",\"parameter\":\"pan\",\"points\":[{\"beat\":5,\"value\":0.5},{\"beat\":5.000001,\"value\":0.6}]}"]))
  , ("new notes require an unambiguous clip with matching scope",Right $
      let p = fixture {projectClips = primary {clipId=Id "overlap"} : projectClips fixture}
          add = json "{\"op\":\"insert\",\"start\":5,\"duration\":0.2,\"pitch\":65,\"velocity\":0.5}"
      in rejected "ambiguous-clip" (draft p scope [add])
      && rejected "scope-violation" (draft fixture single [add])
      && rejected "missing-clip" (draft fixture scope [put "clipId" (String "d") add]))
  , ("missing source keys, duplicate changes and forged insert IDs fail validation",Right $
      let bad edits = compileProject fixture {projectClips = [primary {clipEdits=edits}]}
      in rejected "orphan-edit" (bad [Omit (Id "a/4")])
      && rejected "duplicate-edit" (bad [Omit (Id "a/1"),Omit (Id "a/1")])
      && rejected "insert-id" (bad [Inserted (Note (Id "a/1") 5 1 64 0.5)]))
  ]

triplet :: Check
triplet = do
  let gen = Generator Arpeggio 3 3 0 60 1 1 1 [0,2,4] 0.8
      p = fixture {projectPatterns = [Pattern (Id "phrase") "Thirds" 1 [] (Just gen) []]}
      selection = put "noteIds" (toJSON [Id "c/phrase.g2/4"]) scope
  c <- draft p selection [liftNote]
  let saved = compiledProject c
  reopened <- case eitherDecode (encode saved) of
    Left message -> Left (problem "test" "roundtrip" (Text.pack message))
    Right value -> compileProject value
  pure (c == reopened && projectPatterns saved == projectPatterns p &&
        case note "c/phrase.g2/4" reopened of
          Just n -> resolvedStart n == 4 + 2/3 && resolvedDuration n == 1/3
          _ -> False)

ramp :: Check
ramp = do
  let setLane t = t {trackAutomation = [Automation Pan [Point 0 (-1),Point 10 1]]}
      p = fixture {projectTracks = map setLane (projectTracks fixture)
                  ,projectConductor = emptyConductor {conductorTempos=[TempoChange 4 60]}}
      window = json "{\"trackId\":\"lead\",\"start\":2,\"end\":6,\"parameter\":\"pan\"}"
      op = json "{\"op\":\"automation\",\"parameter\":\"pan\",\"points\":[{\"beat\":4,\"value\":1}]}"
  c <- draft p window [op]
  -- At 120 then 60 BPM, beats 0, 2, 4, 6, 10 fall at 0, 1, 2, 4, 8 seconds.
  pure (map trackAutomation (projectTracks (compiledProject c)) ==
    [[Automation Pan [Point 0 (-1),Point 2 (-0.75),Point 4 1,Point 6 0,Point 10 1]]
    ,[Automation Pan [Point 0 (-1),Point 10 1]]])

propIsolatedRepeat :: Property
propIsolatedRepeat = forAll (chooseInt (0,2)) $ \repetition ->
  forAll (chooseInt (-16,16)) $ \offset ->
    let first = fromIntegral (4 * repetition) :: Beat
        ident = "c/a/" <> Text.pack (show repetition)
        s = object ["trackId" .= String "lead", "start" .= first, "end" .= (first+4), "noteIds" .= [ident]]
        shift = fromIntegral offset / 64 :: Beat
        command = request s [liftNote,object ["op" .= String "shift","beats" .= shift]]
        untouched = filter ((/=Id ident) . resolvedNoteId) . notes
        test = do
          original <- compileProject fixture
          (changed,report) <- Edit.propose fixture command
          (applied,_) <- Edit.apply fixture report
          restored <- draft (compiledProject applied) s [restore]
          pure (changed == applied && restored == original && untouched changed == untouched original
            && case note ident changed of
              Just n -> resolvedStart n == first + 0.5 + shift && resolvedPitch n == 62.25
              _ -> False)
    in test === Right True

batch :: [Value] -> Value
batch proposals = object ["proposals" .= proposals]

review :: Project -> Value -> [Value] -> Either [DomainError] Value
review p s steps = snd <$> Edit.propose p (request s steps)

propMerge :: Property
propMerge = forAll (chooseInt (1,8)) $ \lift ->
  forAll (shuffle [0 :: Int,1,2]) $ \order ->
    let op ident = put "id" (String ident) $ put "semitones" (toJSON (fromIntegral lift / 8 :: Double)) liftNote
        distant = json "{\"trackId\":\"echo\",\"start\":12,\"end\":16}"
        edits = [(scope,[op "c/a/1"]),(scope,[op "c/b/1"]),(distant,[op "d/a/0"])]
        changedIds = map Id ["c/a/1","c/b/1","d/a/0"]
        outside = filter ((`notElem` changedIds) . resolvedNoteId) . notes
        sequential c (s,steps) = draft (compiledProject c) s steps
        test = do
          original <- compileProject fixture
          reports <- traverse (uncurry (review fixture)) edits
          let rearranged = concatMap (\i -> take 1 (drop i reports)) order
          combined@(candidate,report) <- Edit.merge fixture (batch reports)
          permuted <- Edit.merge fixture (batch rearranged)
          (_, earlier) <- Edit.merge fixture (batch (take 2 reports))
          nested <- Edit.merge fixture (batch (earlier:drop 2 reports))
          preview <- Edit.propose fixture report
          applied <- Edit.apply fixture (json (encode report))
          appliedRequest <- Edit.apply fixture (field "request" report)
          expected <- foldM sequential original edits
          pure (combined == permuted && combined == nested && combined == preview
            && combined == applied && combined == appliedRequest && candidate == expected
            && outside candidate == outside original && field "beforeCount" report == Number 4)
    in test === Right True

mergeExamples :: [(String,Check)]
mergeExamples =
  [ ("overlapping target notes name both proposals and the full occurrence ID",do
      pitch <- review fixture single [liftNote]
      delete <- review fixture scope [put "id" (String "c/a/1") rest]
      pure $ case Edit.merge fixture (batch [pitch,delete]) of
        Left [e] -> errorCode e == "merge-note-conflict" && errorPath e == "clips.c.edits.a/1"
          && all (`Text.isInfixOf` errorMessage e) ["c/a/1","proposals[0]","proposals[1]"]
        _ -> False)
  , ("a stale, unsigned or visibly altered source cannot enter a merge",do
      a <- review fixture single [liftNote]
      b <- review fixture scope [put "id" (String "c/b/1") rest]
      (candidate, report) <- Edit.merge fixture (batch [a,b])
      pure (rejected "revision-conflict" (Edit.merge (compiledProject candidate) (batch [a,b]))
        && rejected "missing-revision" (Edit.merge fixture (batch [request single [liftNote],b]))
        && rejected "report-conflict" (Edit.merge fixture (batch [put "changes" (toJSON ([]::[Value])) a,b]))
        && rejected "missing-revision" (Edit.apply fixture (batch [a,b]))
        && rejected "report-conflict" (Edit.apply fixture (put "beforeCount" (Number 99) report))))
  , ("a merged source carries its own checked report and leaf budget",do
      a <- review fixture single [liftNote]
      b <- review fixture scope [put "id" (String "c/b/1") rest]
      (_,report) <- Edit.merge fixture (batch [a,b])
      let altered = put "beforeCount" (Number 99) report
      pure (rejected "report-conflict" (Edit.merge fixture (batch [altered,a]))
        && rejected "merge-capacity" (Edit.merge fixture (batch (replicate 4 report)))))
  , ("inserts on different clips keep their IDs, and a reserved local ID collides",do
      let n = json "{\"op\":\"insert\",\"start\":5,\"duration\":0.5,\"pitch\":67,\"velocity\":0.5}"
          s = json "{\"trackId\":\"echo\",\"start\":12,\"end\":16}"
      a <- review fixture scope [n]
      b <- review fixture s [put "start" (Number 13) n]
      sameKey <- review fixture scope [put "start" (Number 6) n]
      (candidate, _) <- Edit.merge fixture (batch [a,b])
      pure (fmap resolvedStart (note "c/+0" candidate) == Just 5
        && fmap resolvedStart (note "d/+0" candidate) == Just 13
        && rejected "merge-note-conflict" (Edit.merge fixture (batch [a,sameKey]))))
  , ("neighboring intervals combine at a single frame-linear guard point",mergeCurves)
  , ("overlapping writes to one lane name both ranges",do
      a <- curve fixture 1 4 2 (-0.4)
      b <- curve fixture 3 6 5 0.4
      pure $ case Edit.merge fixture (batch [a,b]) of
        Left [e] -> errorPath e == "tracks.lead.automation.pan" && errorCode e == "merge-automation-conflict"
          && all (`Text.isInfixOf` errorMessage e) ["proposals[0]","proposals[1]"]
        _ -> False)
  , ("distinct boundaries too close for different audio frames cannot merge",do
      a <- curve fixture 1 3 2 (-0.4)
      b <- curve fixture 3.000001 6 5 0.4
      pure (rejected "merge-automation-conflict" (Edit.merge fixture (batch [a,b]))))
  ]

curve :: Project -> Beat -> Beat -> Beat -> Double -> Either [DomainError] Value
curve project first end pos level = review project selection [operation]
  where
    selection = object ["trackId" .= String "lead", "parameter" .= Pan, "start" .= first, "end" .= end]
    operation = object ["op" .= String "automation", "parameter" .= Pan, "points" .= [Point pos level]]

mergeCurves :: Check
mergeCurves = do
  let setLane t = t {trackAutomation = [Automation Pan [Point 0 (-1),Point 10 1]]}
      p = fixture {projectTracks = map setLane (projectTracks fixture)
                  ,projectConductor = emptyConductor {conductorTempos=[TempoChange 4 60]}}
  a <- curve p 2 4 3 (-0.1)
  b <- curve p 4 6 5 0.3
  third <- review p single [liftNote]
  combined@(c, report) <- Edit.merge p (batch [a,b,third])
  reversed <- Edit.merge p (batch [b,third,a])
  applied <- Edit.apply p (json (encode report))
  pure (combined == reversed && combined == applied && map trackAutomation (projectTracks (compiledProject c)) ==
    [[Automation Pan [Point 0 (-1),Point 2 (-0.75),Point 3 (-0.1),Point 4 (-0.5),Point 5 0.3,Point 6 0,Point 10 1]]
    ,[Automation Pan [Point 0 (-1),Point 10 1]]])
