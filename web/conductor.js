// The UI interpolates the native transport between status updates. Musical
// validation and exact beat/frame boundaries still belong to Aya.Conductor.
export function decimal(value) {
  if (typeof value !== 'string' || !value.includes('/')) return Number(value);
  const [a,b] = value.split('/');
  return Number(a)/Number(b);
}

function preceding(points, key, value) {
  let lo = 0, hi = points.length;
  while (lo + 1 < hi) {
    const mid = (lo + hi) >>> 1;
    if (points[mid][key] <= value) lo = mid;
    else hi = mid;
  }
  return points[lo];
}

export function timeline({tempo, conductor = {}}) {
  const tempos = [{beat:0, seconds:0, bpm:tempo}];
  for (const point of conductor?.tempos ?? []) {
    const beat = decimal(point.beat), bpm = decimal(point.bpm), prev = tempos.at(-1);
    if (beat < prev.beat || !(bpm > 0) || !Number.isFinite(beat+bpm)) continue;
    const seconds = prev.seconds + (beat-prev.beat)*60/prev.bpm;
    if (beat === prev.beat) prev.bpm = bpm;
    else tempos.push({beat, seconds, bpm});
  }
  function nominal(beat) {
    const p = preceding(tempos, 'beat', beat);
    return p.seconds + (beat-p.beat)*60/p.bpm;
  }
  const anchors = [{beat:0, seconds:0, nominal:0, scale:1}];
  for (const point of conductor?.anchors ?? []) {
    const beat = decimal(point.beat), seconds = decimal(point.seconds), prev = anchors.at(-1);
    if (beat <= prev.beat || seconds <= prev.seconds || !Number.isFinite(beat+seconds)) continue;
    const reference = nominal(beat);
    prev.scale = (seconds-prev.seconds)/(reference-prev.nominal);
    anchors.push({beat, seconds, nominal:reference, scale:1});
  }
  function beatToSec(beat) {
    const a = preceding(anchors, 'beat', beat);
    return a.seconds + (nominal(beat)-a.nominal)*a.scale;
  }
  function secToBeat(seconds) {
    const a = preceding(anchors, 'seconds', seconds);
    const time = a.nominal + (seconds-a.seconds)/a.scale;
    const p = preceding(tempos, 'seconds', time);
    return p.beat + (time-p.seconds)*p.bpm/60;
  }
  function bpmAt(beat) {
    return preceding(tempos, 'beat', beat).bpm / preceding(anchors, 'beat', beat).scale;
  }
  const markers = (conductor?.markers ?? []).map(({name,beat,seconds},index) => ({
    name, index, beat:beat == null ? secToBeat(decimal(seconds)) : decimal(beat),
    seconds:seconds == null ? beatToSec(decimal(beat)) : decimal(seconds),
  })).sort((a,b)=>a.beat-b.beat);
  return {beatToSec,secToBeat,bpmAt,markers};
}

export function clockLabel(seconds) {
  const ms = Math.round(Math.max(0,seconds)*1000);
  const pad = (v,width=2) => String(v).padStart(width,'0');
  return `${pad(Math.floor(ms/60000))}:${pad(Math.floor(ms/1000)%60)}.${pad(ms%1000,3)}`;
}

// Keep positive-denominator fractions intact; don't silently round an anchor.
function timeValue(raw, label) {
  const value = String(raw).trim();
  if (!/^(?:\d+(?:\.\d*)?|\.\d+|\d+\/[1-9]\d*)$/.test(value) || !Number.isFinite(decimal(value))) {
    throw new Error(`${label}を 1.2 や 4/3 のように入力してください`);
  }
  return value.includes('/') ? value : Number(value);
}

export function changePoint(project, group, index, params) {
  const conductor = {...project.conductor};
  const items = [...(conductor[group] ?? [])];
  if (index >= 0) items.splice(index,1);
  if (params) {
    if (group === 'markers') {
      const name = params.name.trim(), unit = params.unit;
      if (!name || items.some(p=>p.name===name)) throw new Error('ほかの目印と区別できる名前を付けてください');
      const value = timeValue(params.value, '位置');
      const beat = unit==='seconds' ? timeline(project).secToBeat(decimal(value)) : decimal(value);
      if (beat > project.lengthBeats + 1e-9) throw new Error('曲の長さを超えています');
      items.push({name,[unit]:value});
    } else {
      const beat = timeValue(params.beat,'拍');
      if (decimal(beat)>project.lengthBeats) throw new Error('曲の長さを超えています');
      if (items.some(p=>decimal(p.beat)===decimal(beat))) throw new Error('同じ拍に設定があります');
      if (group==='anchors') {
        const seconds = timeValue(params.seconds,'秒数');
        if (!(decimal(seconds)>0 && decimal(beat)>0)) throw new Error('曲頭は0秒で固定です。正の拍と秒を指定してください');
        items.push({beat,seconds});
      } else {
        const bpm = timeValue(params.bpm,'BPM');
        if (!(decimal(bpm)>0)) throw new Error('正のBPMを指定してください');
        items.push({beat,bpm});
      }
      items.sort((a,b)=>decimal(a.beat)-decimal(b.beat));
      if (group==='anchors' && items.some((p,i)=>i && decimal(p.seconds)<=decimal(items[i-1].seconds))) {
        throw new Error('拍が進む順に、秒数も増えるようにしてください');
      }
    }
  }
  conductor[group] = items;
  return {...project,conductor};
}

export function conductorPanel(project, map, beat, esc) {
  const {tempos=[], anchors=[], markers=[]} = project.conductor ?? {};
  const input = (key,value,label) => `<input name="${key}" value="${esc(value)}" aria-label="${label}" required autocomplete="off">`;
  const controls = (group,index,position) => `<div class="cue-tools">
    <button type="button" data-action="jump-cue" data-beat="${position}" title="この位置へ移動">↦</button>
    <button type="submit">${index<0?'追加':'更新'}</button>
    ${index<0?'':`<button type="button" class="text-danger" data-action="remove-cue" aria-label="この設定を削除">×</button>`}
    </div>`;
  const row = (group, attributes, i = -1) => {
    const point = attributes, position = point.beat == null ? map.secToBeat(decimal(point.seconds)) : decimal(point.beat);
    const marker = group==='markers';
    const fields = marker
      ? `${input('name',point.name,'目印の名前')}${input('value',point.beat ?? point.seconds,'目印の位置')}<select name="unit" aria-label="目印の単位"><option value="beat">拍</option><option value="seconds" ${point.beat==null?'selected':''}>秒</option></select>`
      : `${input('beat',point.beat,'開始からの拍')}${group==='anchors'?input('seconds',point.seconds,'同期する秒数'):input('bpm',point.bpm,'BPM')}`;
    return `<form class="cue-form ${marker?'is-marker':''}" data-group="${group}" data-index="${i}">
      ${fields}${controls(group,i,position)}
      <small>${i<0?'新規':`${decimal(position).toFixed(3)} 拍 · ${clockLabel(map.beatToSec(position))}`}</small>
    </form>`;
  };
  const at = Number(beat.toFixed(5));
  return `<section><h3 class="inspector-heading">目印 <small>MARKERS</small></h3>
    <p class="inspector-note">曲頭を0拍として、拍か秒で位置を指定します。↦ で移動できます。</p>
    <button class="wide-button subtle-accent" data-action="drop-marker">＋ 今の位置に目印を置く</button>
    ${row('markers',{name:`Cue ${markers.length+1}`,beat:at})}
    ${map.markers.map(p=>row('markers',markers[p.index],p.index)).join('')}</section>
    <section><h3 class="inspector-heading">テンポ <small>BEAT · BPM</small></h3>
    <p class="inspector-note">左の拍から右のBPMで進みます。同期点の間は、全体の速さも調整されます。</p>
    ${row('tempos',{beat:at,bpm:project.tempo})}${tempos.map((p,i)=>row('tempos',p,i)).join('')}</section>
    <section><h3 class="inspector-heading">映像に合わせる <small>BEAT · SEC</small></h3>
    <p class="inspector-note">左の拍を右の秒に合わせます。同期点の間はテンポの比率を保ち、最後の同期点を過ぎると指定したテンポに戻ります。分数も使えます。</p>
    ${row('anchors',{beat:at,seconds:Number(map.beatToSec(at).toFixed(6))})}${anchors.map((p,i)=>row('anchors',p,i)).join('')}</section>
    <section><h3 class="inspector-heading">全パートを止める <small>48 kHz</small></h3>
    <p class="inspector-note">指定フレームから先を無音にします。1秒は48,000フレームです。</p>
    <div class="cue-stop"><input id="silence-frame" type="number" min="0" step="1" aria-label="無音の開始フレーム" placeholder="未設定" value="${esc(project.silenceFrame ?? '')}">
    <button data-action="set-silence">設定</button><button data-action="clear-silence">解除</button></div></section>`;
}
