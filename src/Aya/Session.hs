-- | One admission boundary for the editor, command line and session tools.
-- Audition and commit make the same demands on the audio engine.
module Aya.Session
  ( prepare, prepareEdit, preparePerformance, Prepared
  ) where

import Aya.Audio (AudioPlan)
import Aya.Compile (Compilation, compileProject)
import Aya.EnginePlan (toAudioPlan)
import Aya.Performance (PerformanceRules, PerformanceEvents, PerformanceReport, perform)
import Aya.Project (DomainError, Project)
import Data.Aeson (Value)

type Prepared = (Compilation, AudioPlan)

prepare :: Project -> Either [DomainError] Prepared
prepare project = compileProject project >>= prepareCompilation

prepareCompilation :: Compilation -> Either [DomainError] Prepared
prepareCompilation compilation = do
  plan <- toAudioPlan compilation
  pure (compilation, plan)

prepareEdit :: (Project -> Value -> Either [DomainError] (Compilation, Value))
            -> Project -> Value -> Either [DomainError] (Prepared, Value)
prepareEdit edit project request = do
  (compilation, report) <- edit project request
  prepared <- prepareCompilation compilation
  pure (prepared, report)

preparePerformance :: Project -> PerformanceRules -> PerformanceEvents
                   -> Either [DomainError] (Prepared, PerformanceReport)
preparePerformance project rules events = do
  (performance, report) <- perform project rules events
  prepared <- prepare performance
  pure (prepared, report)
