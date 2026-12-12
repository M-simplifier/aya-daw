# WAV analysis and gain mastering

```text
aya-score analyze mix.wav
aya-score analyze lead.wav ambience.wav
aya-score schema master
aya-score master mix.wav master.json mix-master.wav
```

`analyze` and `master` print versioned JSON on standard output. The shared WAV
reader accepts little-endian RIFF, including integer PCM16/24 and IEEE float32,
at 8–384 kHz with one or two channels. The input limit is 256 MiB on disk and
24 Mi samples after decoding (about 4 min 22 s for 48 kHz stereo). Samples are
held in a packed `Float` buffer. Loudness keeps a 100 ms energy series, and
spectral work buffers are sized by the sample rate.

## Read an analysis report

| Field | Measurement |
| --- | --- |
| `summary.integratedLufs` | K-weighted loudness with the −70 LUFS absolute gate and the −10 LU relative gate. Complete 400 ms blocks begin every 100 ms, rounded to frames. |
| `summary.samplePeakDbfs`, `summary.truePeakDbtp` | Largest original sample magnitude and interpolated peak estimate. `truePeakAtSeconds` gives a time in the estimated waveform and `truePeakChannel` is one-based. |
| `windows` | Half-second, half-open ranges with sample frames and seconds. Each records RMS, per-channel min/max and DC offset, sample peak and the number of samples with magnitude at least 0.999. Loudness at the end of a complete window uses the preceding 400 ms (momentary) or 3 s (short-term). |
| `bands`, `bandRmsDbfs` | The band definitions and whole-file RMS levels, with levels in the same order as `bands`. `windows[].bandRmsDbfs` gives the same measurements per range. |
| `summary.stereo`, `windows[].stereo` | Mean-removed Pearson correlation, mid/side levels, right-minus-left RMS balance in dB, and the level change from averaging left and right to mono. |
| `findings` | Localized peak events and measured conditions to investigate, with suggested listening or editing steps. |

`null` means the value is undefined or unavailable. This includes integrated
loudness below the gate, missing time history, a zero-amplitude dB reading, an
entire band extending beyond Nyquist, and correlation with a silent or constant
channel. Waveform extremes, frame counts and sample rates retain their numeric
values for silence.

Band levels use a power-of-two FFT of at least 62.5 ms. The half-hop sine taper
has squared weights that sum to one across overlapping blocks. Aya accumulates
the channel powers in each Hz range and then converts to dBFS. This keeps stereo
polarity cancellation out of the band energy measurement.

Integrated loudness follows Annex 1 for mono and stereo. Aya uses the listed
48 kHz coefficients and the De Man bilinear prototype for other rates. The
true-peak estimate evaluates the Annex 2 four-phase FIR on both channels, also
checking original samples. The interpolation filter and the finite sampling
grid affect estimates, particularly as frequency approaches Nyquist.
[ITU-R BS.1770-5](https://www.itu.int/rec/R-REC-BS.1770-5-202311-I/_page.print), [De Man 2018](https://aes.org/publications/elibrary-page/?id=19790), [EBU Tech 3341](https://tech.ebu.ch/publications/tech3341/).

## Find where two stems compete

Pass the foreground first and a reference such as an ambience stem second.
The time origins should match. `comparison.windows` covers the time they share,
including a partial final window. Each gives the band levels on both stems and
foreground-minus-reference dB. A negative difference means the reference is
louder in that band. Files with different sample rates are measured on their
own frame clocks at the same times.

`comparison.maskingHighlights` ranks up to twelve intervals to audition. A band
is flagged when the foreground band is at least −65 dBFS and within 12 dB of its
strongest band, and the reference is within 3 dB of that band or louder. Listen
to both stems in the indicated interval and use the indexed `bands` entry to
locate a possible gain or EQ adjustment. This comparison measures coincident
energy in broad bands. Perceived masking also depends on timing, tonal detail
and spatial placement.

## Apply a target loudness and peak ceiling

```json
{
  "targetLufs": -16,
  "ceilingDbtp": -1
}
```

`master` applies one linear gain to all samples. It recalculates the loudness
gates as it seeks the target. If the target and peak ceiling compete, it caps
the gain using the peak ceiling with a 0.5 dB margin and a small quantization
allowance. This preserves dynamics. Silence, very quiet input below the gate,
and clips shorter than 400 ms receive no makeup gain. Peak reduction remains
available for any of these inputs.

Aya measures the exact quantized samples and verifies the estimated peak before
publishing the WAV. The result includes `before`, `after`, `appliedGainDb`,
`peakLimited`, and `targetReached` (within 0.1 LU of the target). Check those
fields when the ceiling caps an otherwise louder master, or when programme
loudness is unavailable. The peak ceiling applies to the estimate in the
exported PCM. Later lossy encoding and resampling can change peak levels.

Output is PCM24 with the source sample rate, channel count and frame count. The
new RIFF contains `fmt` and `data` chunks and the required alignment padding.
Use the source WAV to access any ancillary metadata such as loop and cue points.
Choose a new output path in an existing directory. Aya finishes a temporary WAV
in that directory before publishing it with an exclusive Windows move.
[Microsoft MoveFileExW](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-movefileexw).

## Verify

`cabal test test:analysis-tests` checks PCM16/24 and float32 input against the
997 Hz reference, a peak between samples, stereo fold-down, band energy,
aligned stems at different rates, PCM24 re-read, invalid input and competing
writers. The optional CLI check runs the independent FFmpeg `ebur128` scanner
on synthetic inputs and both mastered outputs.
[FFmpeg ebur128](https://ffmpeg.org/ffmpeg-filters.html#ebur128).

```text
python tests/analysis/ffmpeg_oracle.py PATH_TO_AYA_SCORE PATH_TO_FFMPEG --work .work/analysis-oracle
```

In one Windows run with GHC 9.14.1 and FFmpeg 7.1, Aya and FFmpeg differed by
at most 0.05 LU and 0.08 dBTP across five synthetic comparisons. FFmpeg's
summary prints one decimal place. The peak-constrained output measured −10.5
dBTP in both meters with a requested ceiling of −10 dBTP. With
`--long-seconds 180`, Aya analyzed a three-minute, 48 kHz stereo float32 WAV
in 2.83 seconds and the GHC runtime reported 138 MiB total memory in use.
