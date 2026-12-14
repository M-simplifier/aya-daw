# Change a game's arrangement without restarting the music

[Listen to Prism](https://m-simplifier.github.io/aya-daw/en/#prism) · [日本語](loop.md)

At twelve seconds you hear 20% solo piano, 45% piano with bass and drums, and 35% full band. All three mixes contain the same piano performance. The Windows ZIP includes the editable project, the [score](../examples/prism.score.json), the [mix settings](../examples/prism.loop.json) and all four WAV files in `examples/prism-mixes`.

## Try a different path

Copy `examples/prism.loop.json` to `mine.json`. Replace the point at beat 24 with `[24, "master"]` to keep the full band playing for two seconds longer. Run these lines in the extracted folder.

```powershell
.\aya-score.exe loop examples/prism.aya mine.json
.\aya-score.exe loop examples/prism.aya mine.json my-prism
```

The first command resolves the request without rendering audio or writing anything. For Prism the plan reports 768,000 frames, 12,288,176 WAV bytes (including headers and preview), plus 36,864,000 temporary audio bytes. Allow extra space for the manifest and filesystem. Silence and clipping can only be detected during the render.

The second command creates a new directory. Listen to `my-prism/preview.wav`. Changing just the path leaves the other three WAVs intact. To build the project from source, use `aya-score build examples/prism.score.json prism.aya` and pass that file to `loop`.

## Play it in a game

Use one frame counter for `state-felt.wav`, `state-pulse.wav` and `master.wav`. Read each at `frame % lengthFrames`. Each file is stereo signed little-endian PCM16 at 48 kHz, with a 44-byte header and four bytes per frame. Apply the same weights to both channels. Keep them nonnegative, totaling one. Smooth changes across frames. Each file contains an entire mix, including the response of effects and dynamics to the muted tracks.

The renderer folds the release back over the start, even across multiple periods. It targets the stereo RMS of the master and applies one circular peak envelope to both channels of every mix. Adding a state can change the master. Ship the files from the same render together. Check `seamStep` and listen through the boundary, especially after cutting into a held note. The master must be audible and all arrangements must stay within full scale before folding.

## Write a request

- Start with `{"rmsDbfs":-19}` for one complete period. The target ranges from −90 to 0 dBFS. Peak protection can reduce the actual level.
- Add up to eight `states`, each with a unique lowercase `id` and a `mute` array of track IDs. The original mix is `master`. Run `aya-score schema loop` for the structure.
- An optional `range` selects a half-open interval, for example `{"unit":"beats","start":8,"end":24}`. Earlier notes and effect history carry into the range. New attacks at or after its end are excluded. The default includes the available tail. Use `"loopTail":{"frames":48000,"fadeFrames":2400}` for one second with a 50 ms fade if that much tail is available.
- Add `path` for a preview. Its 1–512 points use absolute project time, start at the selected origin and increase strictly before the end. The virtual closing point repeats the first mix. Each point names one mix or gives positive integer percentages totaling 100. Omit zero weights. Range and path units can be `beats`, `seconds` or integer `frames`. Rational strings such as `"1/3"` are valid for beats and seconds.
- In MCP, pass the request to `aya_loop` as `{"request":{"rmsDbfs":-19},"planOnly":true}`. Omit `planOnly` to write inside the session workspace. The per-export WAV limit is 256 MiB. See `manifestFile` for the unabridged result.

## Reproduce the preview exactly

`manifest.json` lists local offsets for beats, markers and the closed path. Consider a segment of `n` frames. At offset `i` within it, read all mixes at the same current frame. Compute `L` and `R` by multiplying those signed samples by the integer percentages at the two endpoints and summing separately. A named mix means 100%. For each channel, use signed 64-bit arithmetic and round once.

```text
floor(((n-i)*L + i*R + 50*n) / (100*n))
```

Floor negative quotients toward negative infinity. [The independent check](https://github.com/M-simplifier/aya-daw/blob/v0.5.0/tests/loop/run.mjs) compares both channels, including the return to the initial mix.
