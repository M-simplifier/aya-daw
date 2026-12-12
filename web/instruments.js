// Presets only replace explicitly authored patch parameters. Track routing,
// automation, tuning and the gain chosen by the musician stay intact.
import {clamp} from './model.js';

const fracture = {
  attack:.001,release:.044,tone:.85,cutoff:13000,resonance:.32,wobbleRate:2,delaySend:0,
  synth:{oscA:{shape:'saw',ratio:1,level:.8},oscB:{shape:'pulse',ratio:2,level:.65},
    modRatio:3,pmIndex:1.6,pmDepth:3,fold:2,drive:4,bias:-.12,subLevel:.78,subRatio:1,formant:.85,
    vowel:.06,vowelDepth:.82,motionSkew:.21,oscBPm:-.52,ringMix:.15},
};

export const presets = {
  piano: [
    ['コンサート',{attack:.001,release:3.6,tone:.54,cutoff:15500,resonance:.05,delaySend:0}],
    ['夜のフェルト',{attack:.002,release:3.2,tone:.19,cutoff:8500,resonance:.08,delaySend:0}],
    ['フロント',{attack:.001,release:1.8,tone:.83,cutoff:17600,resonance:.04,delaySend:0}],
  ],
  fracture: [
    ['破砕',fracture],
    ['吸い込む',{...fracture,release:.1,tone:.59,wobbleRate:1,
      synth:{...fracture.synth,vowel:.84,vowelDepth:-.75,motionSkew:.76,fold:1.6,pmDepth:4,drive:2.5}}],
    ['水底',{...fracture,attack:.008,release:.15,tone:.21,cutoff:4400,wobbleRate:.5,
      synth:{...fracture.synth,oscB:{shape:'triangle',ratio:1.5,level:.4},modRatio:1,subLevel:.86,
        vowel:.02,vowelDepth:.43,motionSkew:.55,fold:.47,pmIndex:.68,pmDepth:1.2,drive:1.35,ringMix:0}}],
  ],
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
  if (settings.synth) patch.synth = {...track.patch.synth,...structuredClone(settings.synth)};
  return patch;
}

export function availableAutomation({instrument}) {
  const lanes = ['gain','pan','cutoff'];
  if (['bowed','glass','choir'].includes(instrument)) lanes.push('expression');
  if (instrument==='choir') lanes.push('vowel');
  if (instrument==='piano') lanes.push('pedal');
  const synth = instrument==='synth' || instrument==='fracture';
  if (synth||instrument==='wobble') lanes.push('wobbleRate');
  if (synth) lanes.push('pmIndex','fold','drive','vowel');
  if (['bass','pad','bell','lead','pluck','wobble','synth','choir','bowed','glass','piano','fracture'].includes(instrument)) lanes.push('bend');
  return lanes;
}

const round = value=>Math.round(value*100)/100;

// X is the time of maximal movement in a cycle. Y is the destination vowel.
// This diagram describes the two settings, not a measured audio waveform.
export function formantPoint(synth,x,y) {
  return {...synth,motionSkew:round(clamp((x-24)/248,.1,.9)),
    vowelDepth:round(clamp((85-y)/72,0,1)-synth.vowel)};
}

export function formantSketch({motionSkew,vowel,vowelDepth}) {
  const apex = clamp(vowel+vowelDepth,0,1);
  const x=24+248*motionSkew, a=85-72*vowel, b=85-72*apex;
  const path=`M24 ${a} C${12+x/2} ${a} ${12+x/2} ${b} ${x} ${b} C${136+x/2} ${b} ${136+x/2} ${a} 272 ${a}`;
  return `${[0,25,50,75,100].map((v,i)=>`<text x="2" y="${89-18*i}">${v}</text><path d="M24 ${85-18*i}h248" stroke="var(--line)"/>`).join('')}
    <path d="${path} V85H24Z" fill="var(--voice-color)" opacity=".15"/>
    <path d="M${x} 6V91" stroke="var(--voice-color)" stroke-dasharray="2 3"/>
    <path d="${path}" stroke="var(--voice-color)" stroke-width="2" fill="none"/>
    <circle cx="${x}" cy="${b}" r="5.5" fill="var(--voice-color)" stroke="var(--bg)" stroke-width="2"/>
    <text x="24" y="104">1周期の ${Math.round(motionSkew*100)}% で開き ${Math.round(apex*100)}%</text>
    <text x="272" y="104" text-anchor="end">${vowelDepth>0?'+':''}${round(vowelDepth)}</text>`;
}

export function timbreControls(track,defaults,rangeField,velocity=.6) {
  const voices = presets[track.instrument] ?? [];
  const vowel = track.patch.synth?.vowel ?? defaults?.vowel ?? .5;
  const expression = availableAutomation(track).includes('expression');
  const piano=track.instrument==='piano', bass=track.instrument==='fracture';
  const synth={...defaults,...track.patch.synth};
  const keyNames=bass?['F1','G1','A1','C2','D2','F2']:['C3','G3','C4','E4','G4','C5'];
  const pitches=bass?[29,31,33,36,38,41]:[48,55,60,64,67,72];
  return `<div class="timbre">
    ${voices.length?`<div class="voice-choices">${voices.map(([label],i)=>`<button data-action="voice-preset" data-index="${i}">${label}</button>`).join('')}</div>`:''}
    ${track.instrument==='choir'?`<div class="vowel-picker">
      ${['ウ','オ','ア','エ','イ'].map((v,i)=>`<button data-action="vowel" data-index="${i}" aria-pressed="${Math.round(vowel*4)===i}">${v}</button>`).join('')}
      </div>${rangeField('母音の位置','synth','vowel',vowel,0,1,.005)}`:''}
    ${expression?`<button class="wide-button subtle-accent" data-action="expression">${track.instrument==='choir'?'声の強弱':'弓の強弱'}を描く ↗</button>`:''}
    ${piano?`<div class="vowel-picker touch"><span>打鍵</span>${[.26,.6,.92].map((value,i)=>
      `<button data-action="touch" data-value="${value}" aria-pressed="${value===velocity}" title="試奏・PC鍵盤・録音の強さ ${value}">${['弱 p','中 mf','強 ff'][i]}</button>`).join('')}</div>`:''}
    ${bass?`<div class="fracture-tip">母音の動き <span>点をドラッグして開きを調整</span></div>
      <svg class="fracture-map" viewBox="0 0 288 112" role="img" aria-label="母音の行き先と、そこに達するタイミング。下の歪みと母音でも数値指定できます">${formantSketch(synth)}</svg>
      <div class="vowel-picker"><span>始点 %</span>${[0,25,50,75,100].map((v,i)=>`<button data-action="vowel" data-index="${i}" aria-pressed="${Math.round(vowel*4)===i}">${v}</button>`).join('')}</div>
      ${rangeField('うねりの速さ（回／拍）','patch','wobbleRate',track.patch.wobbleRate??2,.5,4,.01)}`:''}
    <div class="test-keys"><span>試奏</span>${keyNames.map((v,i)=>`<button data-action="test-voice" data-pitch="${pitches[i]}">${v}</button>`).join('')}</div>
    ${piano||bass?`<div class="study-actions"><button class="subtle-accent" data-action="study">${piano?'両手の譜例':'唸りの譜例'}を作る</button>
      <button data-action="gesture-lane" data-lane="${piano?'pedal':'wobbleRate'}">${piano?'ペダル':'うねり'}を描く ↗</button></div>
      <p class="inspector-note">${piano?'打鍵の強さを変えて弾き比べられます。ペダルを踏み込むほど離鍵後に響きが残ります。':'低い音で一つずつ試すと、言葉のような動きが聞こえます。'}</p>`:''}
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
