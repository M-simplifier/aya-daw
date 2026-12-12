module Aya.Audio.Layout where

-- Versioned private flat ABI. Offsets are bytes; frame fields are signed Int64,
-- identities Word64, indices/flags Int32 and DSP scalars Double. A single name
-- identifies each independent meaning even when two structures share an offset.

voiceBytes, voiceId, voiceTrackId, voiceActive, voiceTrackSlot, voiceOrigin,
  voiceGateFrames, voiceAge, voiceFrequency, voiceVelocity, voicePhase,
  voiceSecondPhase, voiceFilterLowL, voiceFilterBandL, voiceNoiseSeed,
  voiceReleaseAge, voiceReleaseLevel, voiceSamplePosition,
  voiceSampleInitialized, voiceTargetFrequency, voiceThirdPhase,
  voiceFilterLowR, voiceFilterBandR, voiceEnvelopeLevel, voiceWobblePhase,
  voiceWobbleTone, voiceWobbleResonance, voiceSynth, voiceOnsetFrame, voiceInstrument :: Int
voiceBytes = voiceOnsetFrame + 8
voiceId = 0
voiceTrackId = 8
voiceActive = 16
voiceTrackSlot = 20
voiceOrigin = 24
voiceInstrument = 28
voiceGateFrames = 32
voiceAge = 40
voiceFrequency = 48
voiceVelocity = 56
voicePhase = 64
voiceSecondPhase = 72
voiceFilterLowL = 80
voiceFilterBandL = 88
voiceNoiseSeed = 96
voiceReleaseAge = 104
voiceReleaseLevel = 112
voiceSamplePosition = 120
voiceSampleInitialized = 128
voiceTargetFrequency = 136
voiceThirdPhase = 144
voiceFilterLowR = 152
voiceFilterBandR = 160
voiceEnvelopeLevel = 168
voiceWobblePhase = 176
voiceWobbleTone = 184
voiceWobbleResonance = 192
voiceSynth = 200
-- Mutually exclusive synthesizers share this zeroed, in-place region.
-- The piano has the largest state, including its bank of damped partials.
voiceOnsetFrame = voiceSynth + 256 + 56*48

stateBytes, stateTrackId, statePlanIndex, stateActive, stateGain, statePan,
  stateDelayWrite, stateDelayAge,
  stateFilterG, stateFilterDamping, stateDelayFrames, stateTargetGain,
  stateTargetPan, stateTargetFilterG, stateWobbleStep, stateSynthPmIndex,
  stateSynthFold, stateSynthDrive, stateSynthVowel, stateInstrument,
  stateDelayTarget, stateSilentWrites, stateVoiceCount, stateScratch,
  stateBendEnabled, stateBendScratch :: Int
stateBytes = stateBendScratch + controlPeriod * 8
stateTrackId = 0
statePlanIndex = 8
stateActive = 12
stateGain = 16
statePan = 24
stateDelayWrite = 32
stateDelayAge = 36
stateInstrument = 40
stateDelayTarget = 44
stateSilentWrites = 48
stateVoiceCount = 52
stateFilterG = 56
stateFilterDamping = 64
stateDelayFrames = 72
stateTargetGain = 80
stateTargetPan = 88
stateTargetFilterG = 96
stateWobbleStep = 104
stateSynthPmIndex = 112
stateSynthFold = 120
stateSynthDrive = 128
stateSynthVowel = 136
stateBendEnabled = 144
stateScratch = 152
stateBendScratch = stateScratch + controlPeriod * scratchStride

-- A span never straddles a control tick, tempo edge, note-on or loop wrap.
controlPeriod, scratchStride, scratchFilterG, scratchL, scratchR :: Int
controlPeriod = 32
scratchStride = 24
scratchFilterG = 0
scratchL = 8
scratchR = 16

transportMode, transportFrame, transportNextNote, transportControlTick,
  transportPeakL, transportPeakR, transportOverflows, transportClips,
  transportFade, transportTransitionL,
  transportTransitionR, transportLastL, transportLastR, transportVoiceCount,
  transportTrackCount, transportBusCount, transportTempo, transportBytes :: Int
transportMode = 0
transportFrame = 8
transportNextNote = 16
transportControlTick = 20
transportPeakL = 32
transportPeakR = 40
transportOverflows = 48
transportClips = 56
transportFade = 72
transportTransitionL = 80
transportTransitionR = 88
transportLastL = 96
transportLastR = 104
transportVoiceCount = 112
transportTrackCount = 116
transportBusCount = 120
transportTempo = 128
transportBytes = 136

flatTrackId, flatInstrument, flatMuted, flatGain, flatPan, flatAttackFrames,
  flatReleaseFrames, flatCutoff, flatResonance, flatTone, flatDelaySend,
  flatDelayBeats, flatSampleIndex, flatDelayFeedback, flatAutomationRanges, flatWobbleStep,
  flatSynthShapeA, flatSynthShapeB, flatSynthRatioA, flatSynthRatioB, flatSynthLevelA,
  flatSynthLevelB, flatSynthModRatio, flatSynthPmIndex, flatSynthPmDepth, flatSynthFold,
  flatSynthDrive, flatSynthBias, flatSynthSubLevel, flatSynthSubRatio, flatSynthFormant,
  flatSynthVowel, flatSynthVowelDepth, flatSynthMotionSkew, flatSynthOscBPm, flatSynthRingMix :: Int
flatTrackId = 0
flatInstrument = 8
flatMuted = 12
flatGain = 16
flatPan = 24
flatAttackFrames = 32
flatReleaseFrames = 40
flatCutoff = 48
flatResonance = 56
flatTone = 64
flatDelaySend = 72
flatSampleIndex = 80
flatDelayFeedback = 88
flatDelayBeats = 96
flatAutomationRanges = 320
flatWobbleStep = 160
flatSynthShapeA = 168
flatSynthShapeB = 172
flatSynthRatioA = 176
flatSynthRatioB = 184
flatSynthLevelA = 192
flatSynthLevelB = 200
flatSynthModRatio = 208
flatSynthPmIndex = 216
flatSynthPmDepth = 224
flatSynthFold = 232
flatSynthDrive = 240
flatSynthBias = 248
flatSynthSubLevel = 256
flatSynthSubRatio = 264
flatSynthFormant = 272
flatSynthVowel = 280
flatSynthVowelDepth = 288
flatSynthMotionSkew = 296
flatSynthOscBPm = 304
flatSynthRingMix = 312

flatNoteId, flatNoteTrack, flatNoteStart, flatNoteEnd,
  flatNoteFrequency, flatNoteVelocity :: Int
flatNoteId = 0
flatNoteTrack = 8
flatNoteStart = 16
flatNoteEnd = 24
flatNoteFrequency = 32
flatNoteVelocity = 40

flatTrackCount, flatNoteCount, flatLength, flatTempo, flatMaster,
  flatLoopStart, flatLoopEnd, flatNotesOffset, flatAutomationOffset,
  flatSamplesOffset, flatPCMOffset, flatIntervalsOffset, flatHashesOffset :: Int
flatTrackCount = 8
flatNoteCount = 12
flatLength = 32
flatTempo = 40
flatMaster = 48
flatLoopStart = 56
flatLoopEnd = 64
flatNotesOffset = 72
flatAutomationOffset = 80
flatSamplesOffset = 88
flatPCMOffset = 96
flatIntervalsOffset = 104
flatHashesOffset = 112

flatTempoCount, flatSilenceFrame, flatTempoOffset, flatMixBase :: Int
flatTempoCount = 120
flatSilenceFrame = 128
flatTempoOffset = 136
flatMixBase = 144

-- The controller observes both banks under the existing status sequence lock.
sharedMessage, sharedMessageBytes, sharedTrackPeaks, sharedBusPeaks,
  sharedTrackCount, sharedBusCount :: Int
sharedMessage = 144
sharedMessageBytes = 112
sharedTrackPeaks = 256
sharedBusPeaks = 776
sharedTrackCount = 904
sharedBusCount = 908

flatSampleId, flatSampleRate, flatSampleChannels, flatSampleFrames,
  flatSampleData :: Int
flatSampleId = 0
flatSampleRate = 8
flatSampleChannels = 12
flatSampleFrames = 16
flatSampleData = 24
