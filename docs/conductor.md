# Tempo and picture cues

Put the note you want to hear at the beat where it belongs in the score. Then
pair that beat with the elapsed seconds of the picture cut. The conductor
recalculates the playback clock while notes, clips and automation stay on
their authored beats. Name cues with markers so you can refer to them during
editing and review.

```powershell
aya-score build examples/conductor-picture.score.json iris.aya
aya-score inspect iris.aya
aya-score render iris.aya iris.wav
```

In [Light Through an Iris](../examples/conductor-picture.score.json), the bell
at beat 2 meets the cut at exactly 1.2 seconds. The pad held from beat 3 to beat
5 crosses the tempo change at beat 4. The bell at beat 6 marks 3.6 seconds.
The arrangement ends at 5.6 seconds, before the rendered release and delay tail.

| Beat | Seconds | Frame at 48 kHz | Effective BPM from this beat |
| ---: | ---: | ---: | ---: |
| 0 | 0 | 0 | 100 |
| 2 | 1.2 | 57600 | 150 |
| 4 | 2 | 96000 | 75 |
| 6 | 3.6 | 172800 | 60 |
| 8 | 5.6 | 268800 | |

## Authoring a clock

The optional `conductor` object belongs in a score or `.aya` file. Its
`tempos`, `anchors` and `markers` arrays each default to empty. Time starts
at zero and a beat is one quarter note. Exact decimals such as `1.2` and
fractions such as `"1001/24000"` work in conductor fields. Project note and
clip beats keep the version 1 numeric JSON representation.

```json
{
  "tempos": [{"beat": 4, "bpm": 60}],
  "anchors": [{"beat": 2, "seconds": 1.2}, {"beat": 6, "seconds": 3.6}],
  "markers": [{"name": "Iris opens", "seconds": 1.2}, {"name": "Reflection", "beat": 4}]
}
```

- Tempo changes take effect at their beat. The project's `tempo` supplies the
  initial BPM until a tempo change sets a new value. A change at beat 0 can
  override that initial BPM.
- An anchor asks for a specific beat to occur at a specific elapsed time.
  Beat 0 is fixed at 0 seconds. You can leave that pair implicit. Enter
  successive anchors in ascending order of both beat and seconds.
- Give each marker a unique name and exactly one position. If you move the
  first anchor in the example, the `Iris opens` marker stays at 1.2 seconds
  while the `Reflection` marker moves in seconds and stays at beat 4. Markers
  can be on either song endpoint.

## Playback and sample boundaries

Aya first integrates the nominal tempo changes into elapsed time `P(b)`. For
consecutive anchors `(a₀, t₀)` and `(a₁, t₁)`, it maps beat `b` to

```text
t₀ + (P(b) − P(a₀)) × (t₁ − t₀) / (P(a₁) − P(a₀))
```

The proportion preserves the relative tempo changes inside each anchored
section. After the last anchor the clock continues at nominal pace from that
anchor's time. Each segment has positive slope, so the same clock supports
exact beat-to-second and second-to-beat lookups. Scope edits and note placements
can use half-open ranges `[start, end)`.

The audio plan converts both endpoints of a note or loop to the nearest sample,
with ties going to the even frame. It computes duration from the difference of
those endpoints. It reports a timing error when a note, loop or pair of
automation points collapses to one sample position. Effective tempo also
drives the audio plan's tempo-synced effects. If two tempo changes reach the same
sample, the later change takes effect there. The audio plan supports effective
tempos from 20 to 400 BPM and up to four seconds of delay per track.

## Standard MIDI Files

MIDI import uses PPQN to preserve note beats and reads Set Tempo values as
integer microseconds per quarter note. If several Set Tempo events share a
tick, the last event in track and event order wins. The import rounds the
arrangement end up to a bar, including trailing rests from the file. Aya's
legacy numeric note encoding can approximate nonterminating PPQN fractions when
saving an imported project. [Standard MIDI Files specification](https://midi.org/standard-midi-files-specification).

MIDI export writes the effective tempo map, including tempo changes introduced
by sync points. It uses 960 PPQN and whole microseconds per quarter note,
and reports when a tempo position or rate needs rounding. Keep the `.aya`
file to preserve editable anchors and named markers. WAV and stem exports
carry the sample-accurate timing.

## Design references

Ardour distinguishes beat-locked from audio-locked timeline positions. Ableton
Live uses picture hit points to make music follow a video's clock. Aya takes
the named time coordinates directly into the score and rescales the nominal
tempo proportions between them. [Ardour's tempo and time signature guide](https://manual.ardour.org/working-with-tempo-and-meter/),
[Ableton's guide to matching sound to video](https://www.ableton.com/en/live-manual/11/working-with-video/#matching-sound-to-video).
