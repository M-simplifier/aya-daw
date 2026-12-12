// Presets only replace explicitly authored patch parameters. Track routing,
// automation, tuning and the gain chosen by the musician stay intact.
export const presets = {
  choir: [
    ['天井のウ',{tone:.25,attack:.125,release:1.25,cutoff:5500,resonance:.1,delaySend:.18,delayBeats:.75,delayFeedback:.29,synth:{vowel:.04}}],
    ['張るア',{tone:.74,attack:.036,release:.28,cutoff:10400,resonance:.11,delaySend:.075,delayBeats:.75,delayFeedback:.2,synth:{vowel:.49}}],
  ],
  bowed: [
    ['絹の弦',{tone:.26,attack:.072,release:.49,cutoff:4700,resonance:.12,delaySend:.095,delayBeats:.75,delayFeedback:.16}],
    ['弓の返し',{tone:.86,attack:.006,release:.16,cutoff:11000,resonance:.14,delaySend:.045,delayBeats:.5,delayFeedback:.15}],
  ],
  glass: [
    ['氷の縁',{tone:.87,attack:.014,release:.85,cutoff:12000,resonance:.09,delaySend:.17,delayBeats:.625,delayFeedback:.31}],
    ['深い鉢',{tone:.21,attack:.12,release:1.7,cutoff:5300,resonance:.14,delaySend:.125,delayBeats:.75,delayFeedback:.24}],
  ],
  synth: [
    ['折り返す低音',{attack:.004,release:.066,cutoff:7900,resonance:.2,delaySend:0,wobbleRate:2,
      synth:{oscA:{shape:'saw',ratio:1,level:.76},oscB:{shape:'pulse',ratio:2,level:.37},
        modRatio:1.5,pmIndex:1.7,pmDepth:3.3,oscBPm:-.54,ringMix:0,fold:2.1,drive:4.6,bias:.25,
        formant:.74,vowel:.12,vowelDepth:.84,motionSkew:.31,subLevel:.31,subRatio:1}}],
    ['青銅の鐘',{attack:.002,release:.49,cutoff:11100,resonance:.23,delaySend:.2,delayBeats:.75,delayFeedback:.24,
      synth:{oscA:{shape:'sine',ratio:1,level:.86},oscB:{shape:'sine',ratio:2.713,level:.58},
        modRatio:1.421,pmIndex:1.3,pmDepth:0,oscBPm:.46,ringMix:.42,fold:0,drive:0,bias:0,
        formant:.25,vowel:.27,vowelDepth:0,subLevel:.08,subRatio:.5}}],
  ],
};

export function presetPatch(track,index) {
  const [,settings] = presets[track.instrument][index];
  const patch = {...track.patch,...settings};
  if (settings.synth) patch.synth = {...track.patch.synth,...settings.synth};
  return patch;
}

export function availableAutomation({instrument}) {
  const lanes = ['gain','pan','cutoff'];
  if (['bowed','glass','choir'].includes(instrument)) lanes.push('expression');
  if (instrument==='choir') lanes.push('vowel');
  if (instrument==='synth'||instrument==='wobble') lanes.push('wobbleRate');
  if (instrument==='synth') lanes.push('pmIndex','fold','drive','vowel');
  return lanes;
}

export function timbreControls(track,defaults,rangeField) {
  const voices = presets[track.instrument] ?? [];
  const vowel = track.patch.synth?.vowel ?? defaults?.vowel ?? .5;
  const expression = availableAutomation(track).includes('expression');
  return `<div class="timbre">
    ${voices.length?`<div class="voice-choices">${voices.map(([label],i)=>`<button data-action="voice-preset" data-index="${i}">${label}</button>`).join('')}</div>`:''}
    ${track.instrument==='choir'?`<div class="vowel-picker">
      ${['ウ','オ','ア','エ','イ'].map((v,i)=>`<button data-action="vowel" data-index="${i}" aria-pressed="${Math.round(vowel*4)===i}">${v}</button>`).join('')}
      </div>${rangeField('母音の位置','synth','vowel',vowel,0,1,.005)}`:''}
    ${expression?`<button class="wide-button subtle-accent" data-action="expression">${track.instrument==='choir'?'声の強弱':'弓の強弱'}を描く ↗</button>`:''}
    <div class="test-keys"><span>試奏</span>${['C3','G3','C4','E4','G4','C5'].map((v,i)=>`<button data-action="test-voice" data-pitch="${[48,55,60,64,67,72][i]}">${v}</button>`).join('')}</div>
  </div>`;
}

export function envelopeDiagram(patch) {
  const attack = 20 + 60 * Math.log1p(100*patch.attack)/Math.log(1001);
  const tail = 185 + 90 * Math.log1p(50*patch.release)/Math.log(1001);
  return `<svg class="envelope" viewBox="0 0 288 54" role="img" aria-label="立ち上がりと余韻の設定。時間は対数表示">
    <path d="M8 45H280M8 25H280M8 5H280M${attack} 5V45M167 5V45" stroke="var(--line)" fill="none"/>
    <path d="M8 45L${attack} 5H167Q178 42 ${tail} 45" fill="color-mix(in srgb,var(--voice-color) 12%,transparent)" stroke="var(--voice-color)" stroke-width="2"/>
    <circle cx="${attack}" cy="5" r="3" fill="var(--voice-color)"/><circle cx="${tail}" cy="45" r="3" fill="var(--voice-color)"/>
  </svg>`;
}
