# The third bell is a different note

In [the tower score](../examples/edit-repeat.score.json), several appearances of the same bell share a source. A composer asks to move just the third one by an eighth of a beat and raise it by a quarter of a semitone. Changing the source changes every repetition. Copying out the whole phrase loses the ability to revise the common rhythm later. Aya keeps the source and adds a change to one occurrence. [Try it with the CLI](edit.md).

## What survives each translation

| Boundary | Preserved meaning | Where it is checked |
| --- | --- | --- |
| Score to project | Each written source, reusable ID, instrument, sample and placement stays editable. A score is input to a builder. A saved project also holds the result of later edits. | `score/Score.hs` and `scripts/score-smoke.mjs` |
| Project to compilation | Resolve generators and interval transforms, expand clips, apply sparse changes, and retain the note's provenance. A stale or wider edit must fail before it can alter playback. | `Aya.Compile`, `Aya.Edit` and `tests/edit` |
| Beat to frame | Integrate the tempo map in rational arithmetic. Anchors fit the resulting elapsed times to cuts. Round the two **boundaries** of each interval once. | `Aya.Conductor`, `Aya.EnginePlan` and `tests/time` |
| Score to performance | A time-stamped event can sound once, then contribute to a phrase. The emitted notes retain links in the report to triggering and recalled events. | `Aya.Performance` and `tests/performance` |
| Plan to sound | Validate routing, data size, ordering and polyphony. Keep mutable voice and effect state in the renderer. A late excerpt includes the effects of earlier notes. | `Aya.Audio.Plan`, `Aya.Audio.Kernel`, `Aya.Audio.Stream` and `tests/export` |
| Signal to file | Several taps can share a render. The manifest carries frame positions. The analyser measures the quantized master again. | `Aya.Export`, `Aya.Analysis` and `tests/analysis` |

`Aya.Session` brings the compiler and audio admission together. The editor service, score commands and MCP call it before a project or performance is played or written. They share failure paths and codes. A browser can draw a proposal without making it the committed score. During an A/B listen, the monitor may have different track order and a different timeline. Native status uses that plan's IDs and clock. Stopping restores the committed score. See the [API contract](INTERFACES.md).

## Which time is exact?

A cue at 1.2 s maps to frame 57,600 at 48 kHz. The first nonzero sample may arrive later when the envelope starts at zero. A video frame in a browser has a presentation time of its own. Use the [picture test](film.md) for those offsets and the [conductor example](conductor.md) for exact frame placement. The wire formats also matter. [Beat fields](exact-beats.md) accept rational strings as well as numbers. MIDI rounds to ticks and integer microseconds.

[Clock](../src/Aya/Time.hs) maps positions between two named axes. Composition pulls the second map’s breakpoints back into the first domain. A note travels forward through both boundaries. A varying touch can be sampled at its arrival by pulling the signal back along that same map. [Weave](time.md) applies this operation to selected placements. The conductor composes the tempo and picture clocks for the entire piece.

A reverb tail also depends on the path to that position. [Offline auditions](audition.md) restore [DSP checkpoints](rewind.md) and replay the missing history to the requested frame. Live transport keeps its reset and chase behaviour.

The audio package has no JSON dependency. The native worker receives a flat plan, checks it and acknowledges a generation. Windows supplies the clock and audio buffers. State for compatible notes and named effects can survive a plan replacement. A seek reconstructs a different history from a full-prefix offline render. [Playback contract](audio-contract.md) · [Measurements and reproduction](render-engine.md).

## Why the master and stems can disagree

Consider a compressor on a pad that listens to a lead. Muting the lead to render the pad also changes the gain calculation. A tap taken while both play preserves the sidechain. The bundle exporter captures that trace. Routing, shared returns, master gain and nonlinear processing can still make the sum of isolated files differ from the master. Use `export` with named taps when that relationship matters. The older `/api/export` path renders solo tracks separately. See [mixer signal flow](mixer.md) and [stem semantics](export.md).

When a game adds one group at a time, there is another option. Let `F(S)` be the rendered mix with active tracks `S`, including effects, history and any loop fold. For nested sets `S₀ ⊂ S₁ ⊂ S₂`, print `F(S₀)`, `F(S₁) − F(S₀)` and `F(S₂) − F(S₁)`. A game can reconstruct each state by summing the first one, two or three files at unity gain in sync. The shared compressor can react to the singer even if the game only adds audio buffers. The cancellation works for the authored order, up to floating-point rounding.

Run `aya-score export song.aya examples/aurora-layers.json stages` on the AURORA project. Play `base.wav` and an ordered prefix of the `layer-*.wav` files. Keep `master.wav` as a reference. A transition interpolates between rendered states. An arbitrary subset or a different performance history needs its own render. [The CLI check](https://github.com/M-simplifier/aya-daw/blob/v0.5.0/tests/export/layers.mjs) rebuilds three mute states independently.

For free movement among arrangements, [loop](loop.en.md) renders a complete stereo mix for each vertex. `planLoop` resolves the clock, release, filenames and PCM layout together. Both the CLI and MCP use the same opaque `LoopPlan`. Each bounce gets its own signal history. A circular gain envelope limits the loudest peak over all arrangements and both channels. Every convex blend therefore inherits the same sample-peak bound, up to quantization. The [preview](../src/Aya/Loop/Preview.hs) reads the delivered integers, interpolates percentages at each frame and rounds once. [An independent test](https://github.com/M-simplifier/aya-daw/blob/v0.5.0/tests/loop/run.mjs) sums the endpoints first and checks both channels throughout the period.

## Where to extend Aya

- Add a score rule in the musical layer. Give it an identity and test its behavior under repetition, clipping and a local override. The renderer needs no new concept when a rule produces ordinary notes.
- Add a built-in voice in `aya-audio`. Define bounds, defaults, plan encoding, runtime initialization and state continuity together. Check the sound as well as the numerical properties. [Three example voices](instruments.md).
- Add a client at the [JSON command line](score-cli.md), [MCP endpoint](mcp.md) or [local editor service](INTERFACES.md). A client can carry a single mixer or conductor section without re-encoding sample data. Use a new output path, inspect it and compare a short render before adopting it.
- Use [CLAP](clap.md) for a trusted external file effect. This adapter lives outside the realtime worker. A separate child limits the effect of a crash. It runs with the caller's access to the machine.

## Design sources and experiments

| Question | Source | Decision to test |
| --- | --- | --- |
| Can two cycles meet after several bars? | [TidalCycles pattern structure](https://tidalcycles.org/docs/reference/pattern_structure/) | In [AURORA](music.md), the sequence `13 n mod 8` visits every eighth-note slot. The site varies the interval to 12 and 16 so the different return times are audible. |
| Can a cut stay fixed when the music moves? | [Ableton on video and tempo](https://www.ableton.com/en/live-manual/12/working-with-video/) | Score edits use a shared map from beats to elapsed time. A marker can stay on either axis. |
| What should a game hand to a composer? | [Audiokinetic's interactive music examples](https://www.audiokinetic.com/download/documents/WwiseProjectAdventure_en.pdf#page=151) | Two event traces yield two recoverable melodies in [Copper Stairs](performance.md). The renderer accepts a finite replay. Live game scheduling belongs to the game. |
| What must the audio worker do on time? | [Microsoft low latency audio](https://learn.microsoft.com/en-us/windows-hardware/drivers/audio/low-latency-audio) | Keep parsing, project compilation and file access off the buffer path. Measure both processing cost and device counters. |
| Can a level report be checked independently? | [ITU-R BS.1770-5](https://www.itu.int/rec/R-REC-BS.1770-5-202311-I/en) | Compare synthetic signals to a separate implementation and [report the residual error](analysis.md). A level target can lose to a peak constraint. |
| How can a model client listen? | [MCP stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio) | Keep stdout for protocol messages, bound request size and offer short before/after audio in an isolated session directory. |

The earlier [English](developer-guide.en.md) and [Japanese](developer-guide.ja.md) implementation essays describe the original engine. For present limits and timings use the versioned release notes and the measured contracts above.
