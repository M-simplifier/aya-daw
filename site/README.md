# Aya website

The four public pages ship as static HTML. Serve this directory at
[the Pages subpath](https://m-simplifier.github.io/aya-daw/).
The musician pages are `/` and `/en/`. The corresponding engineering walkthroughs
are `/developers/` and `/en/developers/`. The site needs no live Aya server, CDN,
account or package install.

## Edit and verify

Run these commands from the repository root with Node 24.

```powershell
node site/scripts/build-pages.mjs
node site/check.mjs
```

Edit `scripts/build-pages.mjs` for the shared layout and musician pages,
`scripts/guide.mjs` for the developer text and Haskell excerpts, and
`scripts/clocks.mjs` for the duet and the wave. The rhythm study uses
`scripts/score-art.mjs` and `scripts/music.mjs`. Commit the regenerated HTML.
The checker verifies the generated
pages against their inputs, links, anchors, release URLs, referenced sources,
metadata, recording formats, checksums, scores and selected musical timings.

With the release built, `node site/check.mjs --wav dist/aurora.wav` compares
the complete WAV against the preview source. Use `--orbit orbit.wav`,
`--straight straight.wav` and `--swell swell.wav` to verify local renders
of the other featured recordings. Each flag takes a path to the full WAV.
With a range-capable HTTP server,
`node site/check.mjs --url https://m-simplifier.github.io/aya-daw/` also
compares all four served pages, requests one MP3 frame from each recording and
checks score downloads. Use the actual preview URL for a local server.

## The Prism loop

Run `node site/scripts/media.mjs .work/release-bin/aya-score.exe --prism`
to update just the stereo PCM16 loop and its waypoint data. Then regenerate
the HTML. `node site/check.mjs --prism dist/Prism.wav` checks the release
file against the exact bytes served to listeners. At 12 seconds the triangle
should show 20% piano, 45% rhythm and 35% full mix. Try Repeat across the end.

## Refresh the recordings

Use the matching release build of `aya-score` and a local FFmpeg installation
with [libmp3lame](https://ffmpeg.org/ffmpeg-codecs.html#libmp3lame).
FFmpeg is a maintainer tool. The website and the Windows ZIP do not ship it.

```powershell
node site/scripts/media.mjs .\.work\bin\aya-score.exe ffmpeg
node site/scripts/build-pages.mjs
node site/check.mjs
```

The second argument can be a path to ffmpeg.exe. The script calls Aya's own
build, weave, field and render commands. It creates these listening examples in a temporary
folder, checks the 48 kHz stereo 24-bit WAVs and encodes 256 kb/s MP3 previews.

- **Two Clocks, One Star** starts with two pianists reading
  [one score](../examples/orbit.score.json). `straight` is that first performance.
  The `weave` command applies [the clocks and touch curves](../examples/orbit.weave.json)
  to make `orbit`. Both recordings run 48 seconds. The hands stop at the end
  of the written music, 44 seconds in, as the piano resonance decays.
  See [the time model](../docs/time.md).
- **Second Swell** comes from `field render` and [a 12-second sound
  score](../examples/field/second-swell.json). Each waveform bar shows the
  larger absolute stereo peak over 4,800 frames, scaled to the clip maximum.
- **AURORA / The Thirteenth Chime** comes from
  [the release score](../examples/aurora.score.json).
  The preview fades the last quiet decay over 0.4 seconds and ends at 2:51.
  The downloadable WAV retains the full tail. The opening dial marks the
  eight chime entries, reaching beat one again as the choir comes in at 20.8 s.
- **Three Notes** is a separate fourteen-bar study. Only the length of
  `strike` changes between scores. The diagrams show a row for each entrance,
  with horizontal position given by the number of eighth notes modulo eight.
- **Four Answers** uses [the repeat score](../examples/edit-repeat.score.json).
  The second take applies the exact report returned by `propose` for
  [one edit](../examples/edit-repeat.json).
- **Copper Stairs** uses [one score](../examples/perform.score.json) and
  [one set of rules](../examples/perform.rules.json). The two `perform` calls
  differ only in their [east](../examples/perform-east.events.json) and
  [west](../examples/perform-west.events.json) event logs.

Review the release inputs before refreshing `assets/media-sources.json`.
It records the score and example digests, full WAV file digest and PCM frame count,
preview length and MP3 digest, and the editor captures. JSON source comparisons
normalize CRLF to LF. The WAV digest includes its header. Encoder versions can
change the MP3 bytes, so retain the checked previews across routine HTML edits.

The three editor views show Aya 0.3. For new screenshots, use a fresh local
Aya session at 1600 × 1000 and update the version label. Open AURORA,
fit the song, select the choir clip at beat 52 and show the sound controls.
Capture the viewport as a baseline JPEG for `aya-studio.jpg`. Also capture
the With AI comparison using the built-in two-semitone proposal and the choir
mixer channel as `aya-ai.jpg` and `aya-mixer.jpg`. The mixer capture shows
playback at 22.930 s with the master lowered to −40 dB for monitoring.
The exported recordings retain the score's original mix. Exclude browser chrome, private projects,
account details and file pickers. Refresh the manifest with the media command.

## Playback checks

[HTML media events](https://html.spec.whatwg.org/multipage/media.html#media-playback)
drive the diagrams. The highlighted position follows playback time, including
after seeking. Browser time updates and MP3 decoding are approximate. The frame
numbers in the guide refer to Aya's source timeline. A native audio control
remains available with scripting disabled. Following the
[W3C audio control guidance](https://www.w3.org/WAI/WCAG22/Understanding/audio-control.html),
playback starts on a listener action and pauses any previous track.
The native range input uses elapsed-time text as described in the
[WAI media seek example](https://www.w3.org/WAI/ARIA/apg/patterns/slider/examples/slider-seek/).

The musician page maps the audio element’s [current playback time](https://html.spec.whatwg.org/multipage/media.html#dom-media-currenttime)
back to beats on the written score. The developer page uses the forward maps
to draw both performed parts. At 14.5 seconds, the duet dials should show
32.00 and 26.38, and the cursor on the developer page should cross the left F.
Switch to the common clock at the same position and both dials should show
29.00. At 24 seconds both versions should show 48.00. Repeat the check at
32 seconds for 64.00, inside the section with two composed clocks.

Check both languages on narrow and wide screens. Confirm no initial audio
request, play each cue, seek with the keyboard and switch studies during playback.
The previous audio should stop. Escape pauses playback. Compare the two edits
and event takes, switch all three studio views, save each score and try the
language links. Repeat without JavaScript to check native playback and links.

Aya's own code is MIT-licensed. See [third-party notices](../THIRD-PARTY.md)
for the Windows distribution.
