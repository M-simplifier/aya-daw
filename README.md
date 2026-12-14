# Aya

[Listen and play with the score](https://m-simplifier.github.io/aya-daw/en/) · [Windows x64](https://github.com/M-simplifier/aya-daw/releases/latest/download/Aya-Windows-x64.zip) · [日本語](README.ja.md) · [0.5.0 release notes](docs/releases/v0.5.0.md)

**Change one entrance of a melody. Let its other appearances remember the original.**

Aya is a local composition studio for Windows. A note can belong to a written phrase, a mathematical pattern or a performance triggered by an event. Arrange those sources together, play them through native Haskell instruments and keep individual changes editable. The graphical studio, the JSON command line and the MCP server share the compiler and audio engine.

[![AURORA in the Aya editor](https://m-simplifier.github.io/aya-daw/assets/aya-studio.jpg)](https://m-simplifier.github.io/aya-daw/en/)

## Change the arrangement while the music keeps playing

[Listen to Prism](https://m-simplifier.github.io/aya-daw/en/#prism). Drums join the piano. Glass rings out at eight seconds. The piece wraps at sixteen. If the player turns back, you can return to solo piano anywhere in the phrase.

The Windows ZIP includes three synchronized stereo PCM16 mixes and a playable `preview.wav` in `examples/prism-mixes`. Try changing the weights at beat 24 in `examples/prism.loop.json`. From the extracted folder, check the duration and disk space, then write to a new directory.

```powershell
.\aya-score.exe loop examples/prism.aya examples/prism.loop.json
.\aya-score.exe loop examples/prism.aya examples/prism.loop.json my-prism
```

[Mix the files in a game](docs/loop.en.md) · [Score](examples/prism.score.json) · [Loop request](examples/prism.loop.json)

## One score, two clocks

[Listen in stereo](https://m-simplifier.github.io/aya-daw/en/). At eight seconds the two pianos begin to disagree. The same F lands at 14½ seconds on the left and 17⅓ on the right. By 24 seconds they agree again. Open `examples/straight.aya` and `examples/orbit.aya` in the Windows download, or [compose your own clocks](src/Aya/Time.hs).

[Exact beats](docs/exact-beats.md) · [Extract a passage with its reverb](docs/audition.md) · [How seeking works](docs/rewind.md) · [Synthesize a shoreline](docs/field.md) · [Growl bass](docs/fracture.md) · [Pitch bends](docs/bend.md)

## Hear the first change

1. Extract the ZIP to a writable folder and double-click **Launch.cmd**. The editor opens in your browser. Playback uses a local native worker. The controls are in Japanese.
2. Open **AURORA** and press Space. A bell sounds every 13 eighth notes against a bar of eight. At 0:20.8 they meet on the downbeat and the choir takes the melody. All 18 tracks are synthesized in Aya. [Listen to the original WAV](https://github.com/M-simplifier/aya-daw/releases/download/v0.5.0/aurora.wav).
3. Select the pink clip at bar 14 on **Aurora**, the second track. Choose **With AI**, **2半音上げる** (up two semitones), **例を試す**, then **差分を表示**. Switch between **A** and **B** to hear the first eight bars of the choir with the band. The example runs locally. You can also copy a request for a model you choose and paste its proposal back.
4. Accept with **この提案を採用** or discard with **採用せず閉じる**. Ctrl+Z undoes the accepted edit. **保存** downloads the editable `.aya` file, with imported samples embedded. **開く** opens it. Save your work and run **Close.cmd** to stop the local service.

[Studio walkthrough](docs/studio.md) · [Mixer controls](docs/mixer-ui.md) · [Music notes](docs/music.md) · [Working with picture](docs/film.md)

## Work without a screen or an audio device

From PowerShell in the extracted folder, try a single change to the third repetition. Use a fresh directory name for each export.

```powershell
.\aya-score.exe capabilities
.\aya-score.exe build examples\edit-repeat.score.json first.aya
.\aya-score.exe propose first.aya examples\edit-repeat.json | Set-Content -Encoding utf8 proposal.json
.\aya-score.exe apply first.aya proposal.json second.aya
.\aya-score.exe render second.aya second.wav
.\aya-score.exe analyze second.wav
```

`query` describes a passage. `preview` renders a candidate without changing the score. `apply` checks the base and the resulting changes again. For a tool client, start `aya-score.exe mcp first.aya new-takes` over stdio with an unused workspace path. The GUI has no built-in cloud connection. A model client can share the data you give it with its provider.

| I want to… | Start here |
| --- | --- |
| Write notes, motifs, Euclidean patterns and fractional pitches | [Score JSON](docs/score-cli.md) · [Motifs](docs/motif-score.md) · [Synth](docs/audio-synth.md) · [Choir, bowed string and glass](docs/instruments.md) |
| Ask for a change to one passage | [Scoped edits and A/B audio](docs/edit.md) · [MCP](docs/mcp.md) |
| Score a moving picture or replay game events | [Conductor](docs/conductor.md) · [Event performances](docs/performance.md) |
| Make room for a lead, print stems or deliver a loop | [Mixer](docs/mixer.md) · [WAV bundles](docs/export.md) · [Loudness and masking](docs/analysis.md) |
| Change instrumentation in a game while the music keeps playing | [Aligned PCM16 mixes and a playable transition](docs/loop.en.md) · [Example](examples/orbit.loop.json) |
| Process a file with a trusted external effect | [Offline CLAP host](docs/clap.md) |
| Follow a note into the engine | [Architecture](docs/architecture.md) · [HTTP and project format](docs/INTERFACES.md) · [Renderer measurements](docs/render-engine.md) |

## Boundaries

Windows x64, WASAPI shared event output, 48 kHz stereo. Up to 64 tracks, 16 buses, 256 patterns, 2,048 clips, 131,072 arranged notes and 256 sustained or releasing voices. CPU cost depends on instruments and effects. Exports support PCM16, PCM24 and float32. MIDI file import accepts PPQN type 0/1, export is type 0 at 960 PPQN. Changing bends within a held note remain approximate.

Open existing v1 projects directly. Keep a backup when moving between releases. Older apps can silently omit new fields. The studio supports embedded samples and keyboard note recording. Multichannel microphone recording, live third-party instrument hosting, VST3 and ASIO are outside this release. Picture and reference ambience stay in the browser and are excluded from rendered audio.

## Build on Windows

Use GHC 9.14.1, Cabal 3.18.2.0, Node 24 and Python 3.13. From PowerShell in the source tree:

```powershell
cabal update
./scripts/build.ps1 -Tests
node scripts/score-smoke.mjs .work/bin/aya-score.exe
node tests/edit/cli.mjs .work/bin/aya-score.exe
node tests/performance/cli.mjs .work/bin/aya-score.exe
node tests/mcp/smoke.mjs .work/bin/aya-score.exe
node --test tests/ui/*.test.mjs
node site/check.mjs
```

For redistribution, run `./scripts/build.ps1 -Release -Tests` followed by `./scripts/package.ps1 -SkipBuild` in a clean checkout. Use the generated ZIP. The release recipe verifies a replaceable GMP DLL and includes its source, notices and replacement instructions. Development executables may link GMP statically.

## License

Aya source and original examples are [MIT](LICENSE). Dependencies retain their own licenses. The Windows package uses **GNU MP under LGPL-3.0-or-later**. Read [THIRD-PARTY.md](THIRD-PARTY.md) before redistributing. Saving music in Aya does not change its ownership or license.
