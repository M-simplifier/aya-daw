# One timeline for playback and export

To print several outputs, call `Aya.Audio.streamAudio` once. For example,
this captures the five seconds starting two seconds into an admitted plan
that has a `lead` track and a `music` bus.

```haskell
{-# LANGUAGE OverloadedStrings #-}
import Aya.Audio
import qualified Data.Vector.Storable as V

excerpt :: AudioPlan -> IO (Either AudioError ())
excerpt plan =
  streamAudio plan 96000 336000 [Master, TrackStem "lead", BusStem "music"] $
    \frame outputs -> print (frame, [(target, V.length v `div` 2) | (target,v) <- outputs])
```

The interval is half-open, in absolute frames at 48 kHz. Its end may reach
`renderLength plan`, which includes estimated release, delay and effect tails.
The renderer disables transport looping, processes the prefix from frame zero
and emits only the requested interval. A late excerpt costs time proportional
to its end position. Memory for capture depends on the number of selected
outputs and the block size. Each callback receives immutable interleaved
stereo `Float` vectors in request order with up to 4,096 frames each. It may
keep those vectors. Exceptions from the sink propagate after resource cleanup.
Empty ranges, empty selections, duplicates and unknown channels fail before
the first callback.

| Output | Signal |
| --- | --- |
| `TrackStem id` | Track instrument, filter, pan, gain, legacy delay and mixer strip, before onward routing |
| `BusStem id` | Bus input sum and bus strip, before onward routing |
| `RawMaster` | Final mix including master processing, gain and transport fade, before the device clip |
| `Master` | The device signal with finite clipping to ±1 |

Track and bus taps share the actual sidechain, send and mute context.
Summing all taps can double-count bus inputs. Master inserts and clipping
can also make summing isolated renders differ from the master. The existing
`renderWav path plan (Just id)` API remains a solo render through the master.

A final cue at frame `f` multiplies each tap by a linear fade during the
preceding 240 frames. At and after `f` the output is zero, including echoes.
The file still reaches the song end and has no extra tail. This fade applies
at the song cue, independently of where an excerpt starts or ends.

## What runs between two device calls

The worker obtains and releases a WASAPI buffer on the same bound thread.
[Microsoft's buffer contract](https://learn.microsoft.com/en-us/windows/win32/api/audioclient/nf-audioclient-iaudiorenderclient-getbuffer#remarks)
is the reason the stream sink, file operations and plan compilation stay
outside this path. Device playback and offline rendering both call the GHC
kernel with the same state layout and signal graph.

1. Split at the next control tick, note onset, tempo step, loop edge, song
   end or host boundary. A span contains at most 32 frames. Onsets are
   ordered by stable identity. A release ending at an onset frees its slot
   in time for the next chord.
2. Stage the filter coefficient for each frame before the track advances
   its smoother. Empty tracks advance only their controls. After a nonzero
   delay write, the ring must receive a full capacity of zeros before it
   can sleep. Even a change of delay time cannot reveal a forgotten echo.
3. Visit sounding voices in ascending physical slot order. A sustained
   Bass, Pad or Lead can carry phases and filter memories in loop arguments.
   The attack, key release and pitch-slew path shares the same oscillator
   and filter equations. The physical order preserves floating-point sums
   when notes retire or move and when a host divides a buffer differently.
4. Run the track delay and [mixer](mixer.md) in sample order, including bus
   and insert tails with a silent source. Publish post-strip linear stereo
   peaks in plan track order and bus declaration order, with a 300 ms
   exponential display decay. The master peak is measured before clipping.

On a plan replacement, the worker rebinds tracks and notes by identity.
Reusing a physical track slot cannot transfer a deleted note or held audition.
A moved note keeps its age. An incompatible instrument switch clears the
shared per-voice instrument memory before another oscillator reads it.

At a tempo step the new BPM applies at its exact frame, even between control
ticks. The delay target changes there and the read distance continues its
one-frame-per-sample slew. The rate curve for a beat-synced oscillator is
split at tempo changes. Each segment integrates the linear rate in cycles
per beat against its own BPM. A seek can therefore recover phase without
turning a tempo jump into a ramp. See the [audio contract](audio-contract.md)
for admission limits and the differences between transport seek and export.

## Reproducing the measurements

[RenderBench.hs](../audio/tools/RenderBench.hs) uses the same score fixtures
and production `processBlock` entry point against [v0.2.0](https://github.com/M-simplifier/aya-daw/tree/v0.2.0/audio)
and the new engine. The probe primes 4,800 frames, runs a collection, times
100 consecutive 480-frame blocks, then checks overflow, sample bounds,
non-silence and a 64-bit hash of all 96,000 output Float bit patterns. It
excludes startup, compilation, device waits, file I/O and hashing. The
unchanged projects have no extra mixer inserts.

Windows x86-64, GHC 9.14.1 native code, `-O2 -threaded` and `+RTS -N1 -A64m -I0`.
Eight runs per build, alternating which version ran first, gave these median
wall-clock nanoseconds per stereo frame on a shared machine.

| Workload | v0.2.0 | New engine | Ratio | Output hash, both builds |
| --- | ---: | ---: | ---: | --- |
| One Lead | 324.7 | 102.0 | 3.18× | `b8f039521b95967f` |
| One Lead, 31 empty tracks | 1,158.2 | 139.6 | 8.30× | `b8f039521b95967f` |
| 24 voices, 12 tracks, including Synth, Wobble and stereo PCM | 3,073.1 | 2,450.1 | 1.25× | `f26926e8286a1431` |
| 256 voices, 32 tracks, eight instrument families | 19,509.7 | 15,317.9 | 1.27× | `7e86892caa0a9625` |
| 256 Pad voices, 32 tracks | 12,413.9 | 8,546.2 | 1.45× | `ab11343e7de6f974` |

The dense run varied from 12,047 to 20,024 ns/frame with the new kernel
and from 16,651 to 22,872 ns/frame with the old one. These are throughput
measurements. They cannot establish a device latency or deadline guarantee.
The timed loop's allocation counter reported 7,200 bytes per 100 blocks
in all new cases. The old band case reported 1,544,000 bytes, the other
old cases 8,000 bytes. The narrower audio self-test measured 24 bytes
around one warmed 4,096-frame block including all instruments. Check again
after changes to GHC or the optimizer. The [GHC dump flags](https://downloads.haskell.org/ghc/9.14.1/docs/users_guide/debugging.html)
`-ddump-simpl -ddump-cmm -ddump-to-file` exposed boxed stereo components,
phase-step closures and a per-sample pointer allocation during development.

In a PowerShell checkout with the project dependencies in Cabal's store, compile
the same probe against each tree into separate object directories.

```powershell
. ./scripts/toolchain.ps1
Initialize-AyaEncoding
$paths = cabal path --output-format=json | ConvertFrom-Json
$db = Join-Path $paths.compiler.'store-path' 'package.db'
$dir = ".work/render-bench"
New-Item -ItemType Directory -Force "$dir/old" | Out-Null
git archive --format=tar --output="$dir/base.tar" v0.2.0 audio
tar -xf "$dir/base.tar" -C "$dir/old"
foreach ($revision in "old","new") {
  $src = if ($revision -eq "old") { "$dir/old/audio" } else { "audio" }
  ghc -XGHC2021 -O2 -threaded -rtsopts -package-db $db -package vector "-i$src" `
    -outputdir "$dir/$revision-objects" -o "$dir/$revision.exe" `
    audio/tools/RenderBench.hs "$src/cbits/aya_native.c" `
    -optc-D_WIN32_WINNT=0x0A00 -lole32 -luuid -lavrt -lwinmm
  if ($LASTEXITCODE -ne 0) { throw "Probe build failed" }
}
1..8 | ForEach-Object {
  $order = if ($_ % 2) { "new","old" } else { "old","new" }
  foreach ($revision in $order) {
    Write-Output "Run $_ $revision"
    & "$dir/$revision.exe" +RTS -N1 -A64m -I0
  }
}
```

Run `cabal test aya-audio:audio-tests --disable-response-files --ar-options=--rsp-quoting=posix --test-show-details=direct` for the
independent direct-form/FIFO impulse comparison, irregular block divisions,
live migration, simultaneous stem ranges, tempo boundaries, meters and cue
checks. The independent fixture compared 18,000 frames across a track reorder
with maximum error zero. Resetting its FIFO at the reorder produced a
maximum difference of approximately 2.58 × 10⁻⁶. This control tests sensitivity
to lost echo state. The hash comparisons cover more instruments but share
the earlier engine's musical assumptions.

For offline playback of arbitrary passages, see [DSP checkpoints](rewind.md) and [the audition command](audition.md).
