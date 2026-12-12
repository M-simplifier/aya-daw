# Mixing in Aya

Open **ミキサー** from the studio header. The horizontal bank follows the
arrangement track order, then the buses. The master stays on the right while
the bank scrolls. The channel name, route, and insert summary each open the
corresponding channel in the side panel.

Drag a fader or type a dB value directly. Enter applies a typed value. A setting
of `0 dB` is unity and `−∞` is silence. Fader drags update the display while
moving and commit to the project on release. Track and bus controls are
independent of source gain and pan automation. The master fader controls the
project's output gain after the master inserts. **M** marks a muted channel
and **S** uses the arrangement's track solo.

## Route an effects return

1. Enter a name such as `残響` and choose **＋ バスを追加**. The name is the bus
   ID in the project. It accepts up to 96 letters, numbers, hyphens, underscores,
   or periods. Aya chooses the next available numbered name for a blank field.
2. Open the bus's **インサート** tab, add **リバーブ**, and set **Wet** to `1` for
   a wet-only return. Expand an insert to edit its parameters. The arrows move
   it earlier or later in the chain and the power icon toggles its bypass.
3. On a source track, keep the direct output and choose `残響` under **センド**.
   Set the send amount and **分岐位置**. The pre-fader tap is after the inserts
   and before gain, pan, and width. The post-fader tap follows those controls.
   Muting a strip silences both taps.

A group bus can receive direct outputs and pass its processed mix to the master
or to another bus. Its **入力** list links to the channels feeding it. Deleting
a bus returns its direct inputs to the master, removes sends to it, and changes
detectors keyed to it back to self detection in one undoable edit.

## Give a lead room in another sound

Add **ダイナミックEQ** to the accompaniment and set **サイドチェイン** to the
lead. The post-strip signal from the lead controls attenuation around the
chosen frequency. Use **周波数**, **Q**, and **最大減衰** to set the affected band
and depth. The compressor can use the same detector routing for broadband
attenuation. Connection choices respect the signal and active detector graph.
Enabling a bypassed insert rechecks its detector edge against the current graph.

## Implementation and verification

Every edit goes through the studio's project history, recovery, and compile
queue. Older projects without a `mixer` field use unity mixer gain, centered
balance, full stereo width, and direct routing to the master. Per-channel
stereo meters read linear L/R peaks from `/api/status` and bind them by channel
ID. Track and bus values are measured post-strip. The master displays the
output peak. Missing samples show a dash, and measured silence shows `−∞`.

The Node tests exercise legacy defaults, routing and sidechain cycles, bypass,
exact numeric edits, insert identities, limits, reference cleanup, and undo.
Headless Chromium exercised the studio at 1280 × 730 and 900 × 550 using a
local API fixture with known peak values. That check covers browser edits and
the mapping from the status payload to the displayed levels.

```powershell
node --test tests/ui/mixer.test.mjs
```

The pre/post terminology follows mixer signal-flow conventions described in the
[Ableton Live manual](https://www.ableton.com/en/live-manual/12/mixing/).
The vertical faders use native range controls with the CSS writing mode and
direction described in [MDN's vertical form controls guide](https://developer.mozilla.org/en-US/docs/Web/CSS/Guides/Writing_modes/Vertical_controls).
