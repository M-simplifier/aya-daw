# Build a sound with Aya's synth

Add a **シンセ** track and open **音色**. Start with oscillator A by itself.
Its frequency ratio of 1 follows each note and the project's tuning. Try a
saw for a bright sustained tone, a triangle for a softer one, or a sine for a
single partial. Bring up oscillator B and choose its ratio. A ratio of 2 is an
octave. Values such as 2.713 create partials that fall between the harmonics.

| To change what you hear | Controls in `patch.synth` |
| --- | --- |
| Choose and balance both sources | `oscA` and `oscB`, each with `shape` (`sine`, `triangle`, `saw`, `pulse`), `ratio` (0.25–16), and `level` (0–1). |
| Generate moving sidebands | `modRatio` (0.25–16) sets the pitch of a sine modulator. `pmIndex` (0–8 radians) sets its depth on A. `oscBPm` (−2–2) scales and can reverse the same modulation on B. Set it to 0 for a stable B. |
| Hear the sum and difference of two partials | `ringMix` (0–1) blends the sum of the oscillators into their product. Try two sine waves with PM at 0 and compare 0 with 1. |
| Roughen the sound | `fold` (0–8) turns peaks back inward, `drive` (0–12) increases the slope before saturation, and `bias` (−1–1) skews positive and negative excursions. |
| Change which part of the buzz speaks | `formant` (0–1) blends in two formant filters. `vowel` (0–1) moves their centers from 330/2220 Hz toward 870/1350 Hz. The ordinary track `cutoff` and `resonance` shape the result. |
| Make timbre move on the beat | `pmDepth` (0–8) adds PM as the motion opens. `vowelDepth` (−1–1) moves the vowel. `motionSkew` (0.1–0.9) changes the fraction of the cycle spent opening. `patch.wobbleRate` sets cycles per quarter note (0.5–4). |
| Keep a stable low note | `subLevel` (0–1) and `subRatio` (0.25–2) control a separate sine. It passes directly to the envelope with the shaped body. |

To hear the speed separately from the tone, sustain E♭2 with `wobbleRate: 2`.
Adjust `fold` and `drive` while the contour repeats at the same speed. Then set
`wobbleRate: 3` for eighth-note triplets. In **動き**, draw changes to the rate,
PM index, fold, drive or vowel across the arrangement. Each note starts a new
cycle. With a held note, changing the rate alters the slope of the current phase.

From the Windows ZIP, open `examples/fold-and-bronze.aya` with Aya’s **開く**
(Open) button. Press **再生** (Play) to hear the bass, then the bell. The same
folder contains the recorded `Fold-and-Bronze.wav` and the original
`synth-patches.score.json`.

The score format accepts the same nested synth patch as the editor. Omitted
fields use the defaults printed by `aya-score schema`. The following four-bar
score uses a saw/pulse fold bass followed by a short metallic bell. The bell
uses two sines with unequal ratios, positive PM on B and ring modulation.
The bass automates its rate and drive on independent lanes.

From the extracted ZIP, the bundled score command can rebuild it:

```powershell
.\aya-score.exe build examples\synth-patches.score.json Fold-and-Bronze.aya
.\aya-score.exe render Fold-and-Bronze.aya Fold-and-Bronze.wav
```

For a source checkout, use `.work\bin\aya-score.exe` after running
`scripts/build.ps1`.

## Signal flow and bandwidth

In steady state, a sine carrier with phase $2\pi f_c t + I\sin(2\pi f_m t)$
produces sidebands at $f_c + k f_m$. Changing `pmIndex` changes their
amplitudes. The beat envelope controls the index and the filter centers; both
carrier frequencies continue following the note. Ring modulation between two
sine carriers adds components at their sum and difference. Bias introduces
even harmonics by adding a quadratic term ahead of the fold and saturation.
The DC blocker removes the resulting average offset. [Chowning's analysis
of modulation spectra](https://aes.org/publications/elibrary/elibrary-page/?id=1954)
derives the corresponding frequency-domain relations.

The oscillator mix and shaper run at 96 kHz. Saw and pulse edges use a
polynomial correction based on phase travel. A half-band FIR decimates to
48 kHz before the two band-pass resonators and final low-pass. When the
carrier and modulation frequencies grow, a bandwidth estimate progressively
reduces PM and shaper depth. Residual aliases can still occur, particularly
for high notes with extreme nonlinear settings. Oversampling raises the
frequency where foldback begins. [Parker, Zavalishin and Le Bivic on aliasing
in nonlinear waveshaping](https://www.dafx.de/paper-archive/2016/dafxpapers/20-DAFx-16_paper_41-PN.pdf)
also describe an analytical alternative.

The editor and score CLI use the same native GHC kernel. See the
[audio contract](audio-contract.md) for transport, automation and live editing.
