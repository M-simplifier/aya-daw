# Scoring to picture in Aya

Open **映像** in the right panel. Open a local video and an optional ambience
file. Video and ambience use the browser’s codecs. WebM or MP4 for picture
and PCM WAV for ambience are practical starting formats.

- Drag the slider to scrub the picture. Release to seek the whole session.
  Enter a time such as `15.200` in **位置（秒）** and click **移動** for a
  precise seek. Both play controls use Aya’s transport.
- Click **目印を追加** to place a marker at the time in that field. Name it
  in the list and click its time to return there. The arranger and **拍と秒**
  show the same project markers. A marker created in the film panel uses
  seconds and stays at that time when the tempo changes.
- Open **ループ（曲と共通）**, enter start and end in seconds, and click
  **この範囲を反復**. **現在位置** copies the session position into its
  adjacent field. This edits the same loop as the main transport.
- Adjust each reference level and its **遅れ（秒）** separately. A delay of
  `0.250` places the first media frame at 0.250 seconds in the project.
  A delay of `-0.250` places the media 0.250 seconds in at the project
  start. Video audio starts at 0%. Ambience starts at 50%. Use the main
  master level for Aya’s music.

Save the Aya project to preserve markers and loop edits. **同期設定を保存**
exports only the two reference levels, mute states and offsets. When you
reopen a project, select your media again and open the saved sync settings.
The browser reads each selected file directly through a scoped object URL
and releases the URL when the selection is removed or replaced. The
project, recovery data and exported audio contain Aya’s composition.
[W3C File API](https://www.w3.org/TR/FileAPI/#url)

## Timing

The panel follows the same estimated song time as the arranger. Aya’s GHC
engine renders the edited composition and supplies the native transport
position. The interface estimates the time of the status snapshot from
the request round trip and advances the position between polls. The
browser handles video decode and reference audio playback.
Scrubbing previews the picture immediately and commits one seek when you
release. The panel uses the composition’s beat/seconds mapping, including
tempo changes and sync points. It pauses its references while the browser
document is hidden.

The follower aligns through `currentTime` when starting, scrubbing, seeking
or crossing a loop. During continuous play it adjusts reference playback
rate by up to 4% for small drift and seeks again at roughly 100 ms of drift.
Following a jump, the ambience can briefly correct by up to 12%. It learns
the reference renderer’s startup lag and uses that estimate to target
the expected resumed time on the next jump, within the current reference
and loop. The adjustment applies during play. A paused seek uses the
specified position.
The standard defines `currentTime` as a time on the media timeline and
leaves each media element’s clock to the browser. Its update events vary in
cadence, so the follower uses the studio clock update. Browsers may require
a separate click before playing reference sound. [HTML media elements](https://html.spec.whatwg.org/multipage/media.html),
[Chromium audio renderer timing](https://chromium.googlesource.com/chromium/src.git/%2B/refs/heads/main/media/renderers/audio_renderer_impl.cc),
[Chrome autoplay policy](https://developer.chrome.com/blog/autoplay/)

Millisecond controls specify positions on the song and media timelines.
Visible video frames depend on the source’s frame rate and decoder.
The native engine reports the render cursor, and audible output also
depends on device buffering. Use the two offset controls to align a
transient or cut by ear and eye on the current output device. [WASAPI rendering](https://learn.microsoft.com/en-us/windows/win32/coreaudio/rendering-a-stream),
[WASAPI audio clock](https://learn.microsoft.com/en-us/windows/win32/api/audioclient/nf-audioclient-iaudioclock-getposition)

## Checks

`node --test tests/film/film.test.mjs` covers fractional display, offsets,
drift correction and sync settings validation.

`python tests/film/browser_check.py --aya <path-to-aya.exe> --ffmpeg <path-to-ffmpeg>`
runs a headless browser and its own Aya instance with a low-volume
synthetic score and generated WebM and WAV. It requires Python Playwright,
Chromium and FFmpeg with VP8 encoding. The check covers decoded frames,
fractional cues, mouse scrubbing, native audio levels, loop wrap, pause
and download/import of settings. The check separately samples the native
render cursor, interpolated UI clock, media clocks and presented video frame
timestamps in continuous playback and a short loop. It also verifies that
a seek requested while a tempo edit awaits compilation reaches the correct
native frame.

On Windows headless Chrome with the early Aya 0.3 build, the synthetic
43-second, 30 fps WebM and WAV produced these p90 position differences
relative to the native render cursor. Loop measurements compare phase
within a 0.6-second loop and verify each reference actually wraps.

| Browser observation | Continuous | Short loop |
| --- | ---: | ---: |
| Interpolated UI clock | 7.0 ms | 5.0 ms |
| Video element position | 6.1 ms | 4.7 ms |
| Presented video frame timestamp | 27.0 ms | 33.0 ms |
| Ambience element position | 40.9 ms | 43.8 ms |

In the initial run, ambience measured 57.0 ms in continuous playback and
72.5 ms in the loop. The improved run used the request midpoint for UI
timing and gave the ambience follower a short recovery after seeks. These
measurements were taken inside the browser and Aya, with browser output
muted for the test.
