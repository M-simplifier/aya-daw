# Mixer signal flow and project format

The optional `mixer` object has the same meaning in a score and in an editable
project. Omit it or use `{}` to keep the original direct sum. Existing track
automation and patch delay work in both modes. See the
[studio mixer guide](mixer-ui.md) for the faders and routing controls.

## Give a melody space

Suppose a sustained pad shares the melody's register. Send both to one room,
then let the melody pull down a narrow band in the pad while it sings. Put the
following object in `mixer`. The track IDs match the Glass Tides example.
Substitute your own melody and accompaniment IDs for another song.

```json
{
  "tracks": [
    { "id": "melody", "sends": [{ "to": "hall", "gain": 0.18 }] },
    { "id": "harmony",
      "inserts": [
        { "type": "highpass", "hz": 85 },
        { "type": "dynamicEq", "key": "melody", "hz": 1600, "q": 1.3,
          "thresholdDb": -36, "depthDb": 6, "attackMs": 3, "releaseMs": 140 }
      ],
      "sends": [{ "to": "hall", "gain": 0.26 }]
    }
  ],
  "buses": [
    { "id": "hall",
      "inserts": [
        { "id": "space", "type": "reverb", "mix": 1, "decay": 2.2, "preDelayMs": 24 },
        { "type": "highpass", "hz": 190 }
      ]
    }
  ],
  "master": [{ "type": "limiter", "ceilingDb": -1 }]
}
```

Set the project master gain to unity when using the limiter's ceiling as a
target. Compare the dynamic EQ bypassed and engaged. If there is little
difference, lower the threshold or move `hz` to the masking register. A key
needs sufficient level **after** its own strip controls. For rhythmic pumping
across the entire spectrum switch to a compressor keyed by a kick track.

## What goes where

1. Each instrument feeds its existing automated track gain, pan and patch delay.
   The resulting stereo signal enters the corresponding mixer strip. If you
   want one shared echo only, set the instrument's own delay send to zero.
2. The strip processes `inserts` in list order. A `pre` send taps this point.
3. Width scales the mid/side difference, then gain and stereo balance act
   independently on the two sides. At the center, pan passes both channels at
   unity. At the extremes it attenuates the opposite side to zero.
4. This post-fader signal feeds the direct `output`, ordinary sends, detector
   keys, meters and track or bus stem taps. Muting a strip also silences its
   pre-sends. Processors continue to drain on silence. A downstream return can
   still ring. The overall project mute/solo selection also gates the sources.
5. A bus sums all its inputs and runs the same strip pipeline. Every route
   terminates at `master`. Master inserts precede project master gain, the
   transport transition, any explicit end fade and final output clipping.

The first source fader and the extra mixer fader are in series. A pre-send is
independent of the extra fader. A fully wet bus (`mix: 1`) adds the effect alone
when the dry signal is already routed to master. Exported bus order follows
the declared array. Summing all stem files together can count one signal
several times and omit master processing. See [export modes](export.md).

## JSON reference

Unknown keys, explicit nulls, invalid references, duplicate routes, nonfinite
values and out-of-range parameters are errors. Arrays default to empty. Supply
only the track overrides you need.

| Field | Meaning and default |
|---|---|
| `tracks`, `buses` | Lists of strips. Each requires `id`. A track references a project track. A bus gets a unique ID, distinct from tracks and `master`. |
| `master` | Ordered insert list for the stereo sum. |
| Strip `output` | Bus ID, or `"master"` by default. |
| Strip `gain`, `pan`, `width`, `mute` | Linear gain 0–4 (1), balance −1–1 (0), width 0–2 (1, with 0 mono), boolean (false). |
| Strip `sends` | Each requires `to`, a bus ID. Linear `gain` 0–2 (0.25), `pre` false. A bus may receive one route per source. |
| Strip `inserts` | Each requires `type`. Optional `id` unique in its rack, `bypass` false. |
| Detector `key` | Optional source track or bus ID for compressor and dynamic EQ. Omit for internal stereo detection. |

Bus and insert IDs allow 1–96 alphanumeric characters, hyphens, periods and
underscores. Up to 64 tracks and 16 buses can feed 64 sends (8 per strip) and
64 inserts (12 per rack, including master). Of those inserts up to 8 can be
reverbs or delays in total. Bypass still counts toward these limits.

Each entry below shows the default values. Frequencies are in Hz (20–20000),
`q` in 0.1–16, `gainDb` in −24–24, `mix` and `damping` in 0–1. Time fields
ending in `Ms` are milliseconds.

| `type` | Parameters and defaults |
|---|---|
| `highpass`, `lowpass` | `hz=1000`, `q=0.707` |
| `eq` | Peaking bell with `hz=1000`, `q=1`, `gainDb=0` |
| `lowShelf`, `highShelf` | `hz=1000`, `gainDb=0`, fixed shelf slope S=1 |
| `compressor` | `thresholdDb=-18`, `ratio=4` (1–40), `kneeDb=6` (0–24), `attackMs=8`, `releaseMs=100`, `makeupDb=0` (−24–24), `mix=1` |
| `dynamicEq` | `hz=1600`, `q=1`, `depthDb=6` (0–24), `thresholdDb=-24`, `attackMs=5`, `releaseMs=140` |
| `reverb` | `decay=1.8` seconds (0.15–12), `size=1` (0.4–2), `damping=0.45`, `preDelayMs=12` (0–250), `mix=0.22` |
| `delay` | `ms=375` (1–2000), `feedback=0.35` (0–0.88), `pingPong=1` (0–1 feedback crossfeed), `damping=0.2`, `mix=0.25` |
| `saturator` | `driveDb=6` (0–36), `mix=1` |
| `limiter` | `ceilingDb=-1` (−24–0), `releaseMs=80` |

Thresholds range from −80 to 0 dBFS, attacks from 0.1 to 250 ms, releases
from 5 to 3000 ms. The limiter has instant attack and links both channels.
Its sample ceiling does not constrain inter-sample peaks or later gain.

## Compilation and live changes

[Aya.Mix](../src/Aya/Mix.hs) decodes the document.
[Aya.Audio.Mix](../audio/Aya/Audio/Mix.hs) exposes editable records and
`compileMixerDetailed`, which returns a structured path and failure or an
opaque `MixPlan`. The [graph compiler](../audio/Aya/Audio/Mix/Graph.hs)
schedules direct routes, sends and enabled detector dependencies for the
same sample. A cycle through any combination of these is rejected. A delay
inside a rack provides its own bounded feedback. A bus cannot feed itself.

The controller packs the plan into the audio publication slot. The
[runtime](../audio/Aya/Audio/Mix/Runtime.hs) checks bounds and dependency
ordering, then binds each stage to owned state at installation. Its eight
fixed stereo delay arenas use 8 MiB in total. No graph search or name
lookup happens inside the sample loop. Reordering tracks or buses preserves
the evaluation order and rebinds the stem indices.

Set an insert `id` to retain compatible state as you change its position
inside the same rack. Without one, positional identity applies. A room or
echo keeps its ring through rerouting and parameter changes. A change of
delay length can change pitch or timing abruptly. Filter changes reset their
coefficient-dependent memories. Bypass and removal retire the stage. Seek
and transport reset invalidate feedback history, so a fresh seek cannot
reconstruct a tail from earlier playback. The engine applies its short
transition when the mix changes. Export estimates extra tail duration along
the longest audio path, including serial effects. This estimate is approximate.

To add a built-in processor, extend `Processor` and its validation, state
compatibility and tail rules in the graph module. Register the document
fields in both directions in the codec. Give the flat stage its own tag,
prepare coefficients outside playback, and update the bounds check and
sample step. Test a signal with an independently predictable result, its
behavior on replacement, and the optimized allocation count. Project files
can select these built-in processors only.

## DSP decisions and checks

[All processors](../audio/Aya/Audio/Mix/DSP.hs) run in Haskell at 48 kHz.

- The [W3C Audio EQ Cookbook](https://www.w3.org/TR/audio-eq-cookbook/)
  supplies the biquad response definitions. Coefficients are normalized
  before publication. Dynamic EQ blends toward a fixed cut with its center
  attenuation controlled in dB. The detector measures broadband stereo
  peaks and reaches full target depth 12 dB above threshold.
- The [Giannoulis, Massberg and Reiss compressor study](https://aes.org/publications/elibrary/elibrary-page/?id=16354)
  motivates feed-forward gain computation, a soft knee and smoothing gain
  reduction in the log domain. The sensor uses the louder side of each frame.
- An orthogonal eight-line Hadamard network follows stereo allpass diffusion.
  [Schlecht and Habets on lossless feedback networks](https://arxiv.org/abs/1606.07729)
  informs that matrix choice. Following their [decay control work](https://dafx17.eca.ed.ac.uk/papers/DAFx17_paper_11.pdf),
  each line gets low-frequency feedback `0.001^(length / (48000 * decay))`.
  Simple one-pole damping shortens high-frequency decay. The room is a
  synthetic effect with an approximate decay target.
- The saturator uses [first-order antiderivative antialiasing](https://doi.org/10.1109/LSP.2017.2675541).
  For `x/sqrt(1+x²)` the divided difference reduces to a sum divided by the sum
  of two square roots, including equal inputs. The wet path has approximately
  half a sample of small-signal delay and rolls off toward Nyquist. Some
  aliasing remains.

On Windows, from the repository root, run the optimized suite with the
project's UTF-8 toolchain settings.

```powershell
. ./scripts/toolchain.ps1
Initialize-AyaEncoding
cabal test aya:mix-tests --disable-response-files --ar-options=--rsp-quoting=posix --test-show-details=direct
```

[The tests](../tests/mix/Main.hs) check the real codec, flat plan and sample
path against scalar routing examples, analytical filter and compressor gains,
impulse timings, a circular-buffer wrap and a live reorder with retained
tails. They report an allocation-counter delta after warm-up and elapsed time
for 48,000 frames with signal on every track, including a graph at the declared
limits. These are mixer measurements only. Device deadlines, whole-engine
performance and musical judgment require separate checks.
