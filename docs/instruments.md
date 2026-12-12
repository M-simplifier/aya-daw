# Play the choir, strings and glass

In [Three Breaths](../examples/three-breaths.score.json), the glass plays
A–B–F–E–D alone. At 2.5 seconds a bowed section answers two octaves lower.
At 5 seconds six voices take the same five notes. At 15 seconds the singers
return to the phrase and lift the F to F♯. In the last chord their major
third sits 14 cents below equal temperament.

Eight bars of music lead into a ninth bar for the room's decay. The silence
cue leaves the final 25 ms of the 22.5-second export silent. The score needs
no samples. With `aya-score.exe` in the current directory on Windows, run

```powershell
.\aya-score.exe build examples\three-breaths.score.json Three-Breaths.aya
.\aya-score.exe render Three-Breaths.aya Three-Breaths.wav
```

Open the `.aya` file in the editor to try the parts separately. Bar eight
includes a small experiment. Hold the high glass notes and look at the
`expression` lane around beat 29. A second push gives the bowl a new
metallic edge without another note. Flatten the three nearby points to
hear the sustained pitch on its own.

## Write a gesture

| Instrument | Try these pitches first | Presets in the editor | What to listen for |
| --- | --- | --- | --- |
| 合唱 / `choir` | G2–G5 | 天井のウ, 張るア | Six staggered entries per note, a moving vowel and a breath on release |
| 擦弦 / `bowed` | C2–C6 | 絹の弦, 弓の返し | Three players. Pressure sharpens the slipping edge of the bow and brings out the upper body resonances |
| 弓奏ガラス / `glass` | C3–G6 | 氷の縁, 深い鉢 | A bright contact, a clear sustained note and slow beating between two close frequencies |

Use **音色** to choose a preset, then try the little **試奏** keyboard.
Presets change the sound settings and leave existing automation in place.
A lane with points takes precedence over its static setting. For example,
remove the `vowel` points to hear the preset's vowel for the entire line.

All three instruments accept `gain`, `pan`, `cutoff` and `expression`
automation. `expression` ranges from 0 to 1 and defaults to 0.6 when the
lane is absent or empty. It controls how the musician sustains the note.
A soft bow rounds the attack, and a stronger voice develops a wider
vibrato. A value of zero throughout gives silence. Moving to zero takes
time because the player's gesture is smoothed and the glass retains energy.
Use a gain fade or an explicit end cue for silence at an exact time.

For the choir, draw `vowel` through U (0), O (0.25), A (0.5), E (0.75)
and I (1). The stationary setting is `patch.synth.vowel` (default 0.37).
Only that field in `patch.synth` affects the choir. For a swell over four
beats, put these fields on a score track and give it a sustained note.

```json
{
  "id": "singers",
  "name": "Singers",
  "instrument": "choir",
  "patch": {"tone": 0.74, "attack": 0.036, "release": 0.28, "synth": {"vowel": 0.49}},
  "automation": [
    {"parameter": "vowel", "points": [[0, 0.12], [1.2, 0.5], [3, 0.48], [4, 0.18]]},
    {"parameter": "expression", "points": [[0, 0.28], [1.6, 1], [3, 0.8], [4, 0]]}
  ]
}
```

The first number of each pair is an absolute quarter-note beat. These lanes
affect all simultaneous notes on that track. Split lines onto separate tracks
for independent mouths or bows. Use note velocity for each note's emphasis
and `patch.tone` for overall brightness.

## How the instruments make sound

[Aya.Audio.Voices](../audio/Aya/Audio/Voices.hs) runs in the same Haskell
kernel during playback and export. At 48 kHz the control targets feed two
one-pole followers, with coefficients 0.003 and 0.00028. For a target `x` a
follower moves from `p` to `p + a * (x - p)` on every sample. Their difference
reveals renewed pressure and relaxation. The faster follower catches a change
in about 7 ms and the slower one in about 74 ms (one time constant each).
A sustained note can therefore acquire a second attack while its oscillator
phase continues. Pitch, phase offsets, motion and noise are repeatable for
the same note identities and playback history.

* **Choir.** A positive opening pulse and a shorter negative closure have
  equal continuous area. Each pair of singers excites four moving resonances.
  A separate fundamental supports notes that fall between resonances. The
  first resonance rises with the pitch in the upper register. This takes a
  cue from [measurements of 22 classical singers](https://www.phys.unsw.edu.au/jw/reprints/SATB.pdf).
  Separate aspiration and pitch fluctuations follow the design questions
  explored in [Ternström and Sundberg's formant synthesis](https://www.isca-archive.org/interspeech_2007/ternstrom07_interspeech.pdf).
  Different vibrato clocks, delayed entries and small pitch offsets give
  the section its width. The [multichannel choir study by Jers and Ternström](https://www.speech.kth.se/qpsr/2005/2005_47_1_001-006.pdf)
  illustrates how individual singers vary within a part.
* **Bowed.** [The UNSW account of bowed-string motion](https://phys.unsw.edu.au/jw/Bows.html)
  describes the nearly periodic slip that gives a steady bow its harmonic
  spectrum. Aya uses two rounded travelling edges, a noise component at
  contact and five resonances for each player. The lower resonances move
  from a larger to a smaller body as the part goes up in register.
* **Glass.** [Rossing's glass harmonica experiments](https://acoustics.org/pressroom/httpdocs/147th/Rossing_Harmonicas1.htm)
  distinguish a sustained rim vibration from the additional modes excited by
  tapping. Aya combines them deliberately. A pressure rise excites two short
  modes at 2.43 and 4.36 times the note frequency, inspired by the bowl
  described in [Rossing's article for Glass Music International](https://glassmusicintl.org/winter_2004.pdf).
  As these fade, a split fundamental and its harmonics remain. Upper
  partials fade between 16.4 and 21.8 kHz.

These are stylized instruments. The choir sings vowel sounds without words.
Very high notes leave fewer harmonics to distinguish vowels. The strings
and glass approximate the audible behavior of contact. They do not solve
the physical motion of a bow, string or glass surface. The suggested pitch
ranges are musical starting points. Voices accept fractional pitches,
and their small pitch movements are intentional.

## Check the rendered sound

Run the [file-level tests](../tests/voice/Main.hs) from a Windows checkout
using the same path encoding as Aya's build script.

```powershell
. .\scripts\toolchain.ps1
Initialize-AyaEncoding
cabal test test:voice-tests --disable-response-files --ar-options=--rsp-quoting=posix
```

They reopen the exported 24-bit stereo WAV, compare the implicit and explicit
pressure settings, and check a sub-Hz pitch edit, both pitch limits,
a held-note crescendo, the vowel's shift of
spectral energy, the bow's gain-matched change in brightness and the decay of
a free glass mode. These checks describe the specified phrases. They cannot
measure vocal intelligibility, listener preference or a device's deadline
margin.
