import {clamp, uid} from './model.js';

const MASTER = 'master';
const BUS_LIMIT = 16;
const SEND_LIMIT = 64;
const SENDS_PER_STRIP = 8;
const INSERT_LIMIT = 64;
const INSERTS_PER_STRIP = 12;
const SPATIAL_LIMIT = 8;
const METER_FLOOR = -60;
const UNITY_FADER = 750;
const MAX_FADER = 1000;

const escape = value => String(value).replace(/[&<>"']/g, character => ({
  '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
})[character]);
const decimals = (value, places = 2) => Number(value.toFixed(places)).toString();
const db = gain => 20 * Math.log10(gain);
const dbText = gain => gain > 0 ? decimals(db(gain)) : '−∞';
const validColor = color => /^#[0-9a-f]{6}$/i.test(color) ? color : '#aab7d1';
const address = (...parts) => JSON.stringify(parts);

const parameter = (name, unit, initial, min, max, step) => ({name, unit, initial, min, max, step});
const frequency = initial => parameter('周波数', 'Hz', initial, 20, 20000, 1);
const resonance = initial => parameter('Q', '', initial, 0.1, 16, 0.01);
const toneGain = parameter('増減', 'dB', 0, -24, 24, 0.1);
const threshold = initial => parameter('しきい値', 'dB', initial, -80, 0, 0.1);
const attack = initial => parameter('アタック', 'ms', initial, 0.1, 250, 0.1);
const release = initial => parameter('リリース', 'ms', initial, 5, 3000, 1);
const wet = initial => parameter('Wet', '×', initial, 0, 1, 0.01);
const filter = {hz: frequency(1000), q: resonance(0.707)};
const shelf = {hz: frequency(1000), gainDb: toneGain};
const processors = {
  highpass: {name: 'ハイパス', parameters: filter},
  lowpass: {name: 'ローパス', parameters: filter},
  eq: {name: 'パラメトリックEQ', parameters: {hz: frequency(1000), q: resonance(1), gainDb: toneGain}},
  lowShelf: {name: 'ローシェルフ', parameters: shelf},
  highShelf: {name: 'ハイシェルフ', parameters: shelf},
  compressor: {name: 'コンプレッサー', keyed: true, parameters: {
    thresholdDb: threshold(-18), ratio: parameter('比率', ':1', 4, 1, 40, 0.1),
    attackMs: attack(8), releaseMs: release(100), kneeDb: parameter('ニー', 'dB', 6, 0, 24, 0.1),
    makeupDb: parameter('メイクアップ', 'dB', 0, -24, 24, 0.1), mix: wet(1),
  }},
  dynamicEq: {name: 'ダイナミックEQ', keyed: true, parameters: {
    hz: frequency(1600), q: resonance(1), depthDb: parameter('最大減衰', 'dB', 6, 0, 24, 0.1),
    thresholdDb: threshold(-24), attackMs: attack(5), releaseMs: release(140),
  }},
  reverb: {name: 'リバーブ', spatial: true, parameters: {
    decay: parameter('残響時間', '秒', 1.8, 0.15, 12, 0.01), size: parameter('サイズ', '×', 1, 0.4, 2, 0.01),
    damping: parameter('減衰', '×', 0.45, 0, 1, 0.01), preDelayMs: parameter('プリディレイ', 'ms', 12, 0, 250, 1), mix: wet(0.22),
  }},
  delay: {name: 'ディレイ', spatial: true, parameters: {
    ms: parameter('遅延時間', 'ms', 375, 1, 2000, 1), feedback: parameter('フィードバック', '×', 0.35, 0, 0.88, 0.01),
    pingPong: parameter('左右往復', '×', 1, 0, 1, 0.01), damping: parameter('減衰', '×', 0.2, 0, 1, 0.01), mix: wet(0.25),
  }},
  saturator: {name: 'サチュレーター', parameters: {driveDb: parameter('ドライブ', 'dB', 6, 0, 36, 0.1), mix: wet(1)}},
  limiter: {name: 'リミッター', parameters: {ceilingDb: parameter('天井', 'dB', -1, -24, 0, 0.1), releaseMs: release(80)}},
};
const stripParameters = {
  pan: parameter('定位', '', 0, -1, 1, 0.01),
  width: parameter('ステレオ幅', '×', 1, 0, 2, 0.01),
};
const sendGain = parameter('送信量', '×', 0.25, 0, 2, 0.01);

function describeMixer(project) {
  const mix = project.mixer ?? {};
  const strips = new Map(mix.tracks?.map(strip => [strip.id, strip]));
  const tracks = project.tracks.map(source => ({kind: 'track', id: source.id, name: source.name,
    color: validColor(source.color), source, strip: strips.get(source.id) ?? {}}));
  const buses = (mix.buses ?? []).map(strip => ({kind: 'bus', id: strip.id, name: strip.id, color: '#7bd0bc', strip}));
  const master = {kind: MASTER, id: MASTER, name: 'マスター', color: '#ffc177', strip: {inserts: mix.master}};
  const channels = [...tracks, ...buses];
  const byId = new Map(channels.map(channel => [channel.id, channel]));
  const edges = new Map(channels.map(({id, strip}) => [id, [
    ...(strip.output && strip.output !== MASTER ? [strip.output] : []), ...(strip.sends ?? []).map(send => send.to),
  ]]));
  for (const {id, strip} of channels) {
    for (const insert of strip.inserts ?? []) {
      if (insert.key && !insert.bypass) edges.get(insert.key)?.push(id);
    }
  }
  const inserts = [...channels, master].flatMap(({strip}) => strip.inserts ?? []);
  const spatial = inserts.filter(insert => processors[insert.type]?.spatial).length;
  const sends = channels.reduce((count, channel) => count + (channel.strip.sends?.length ?? 0), 0);
  return {tracks, buses, master, channels, byId, edges, inserts: inserts.length, spatial, sends};
}

function reaches(edges, start, target) {
  const visited = new Set();
  const pending = [start];
  while (pending.length) {
    const id = pending.pop();
    if (id === target) return true;
    if (visited.has(id)) continue;
    visited.add(id);
    pending.push(...(edges.get(id) ?? []));
  }
  return false;
}

function busChoices(view, channel, mode, index) {
  const excluded = new Set((channel.strip.sends ?? []).filter((_, i) => i !== index).map(send => send.to));
  if (mode === 'send') excluded.add(channel.strip.output ?? MASTER);
  return view.buses.filter(bus => !excluded.has(bus.id) && !reaches(view.edges, bus.id, channel.id));
}

function keyChoices(view, channel, bypass = false) {
  return view.channels.filter(key => bypass || channel.kind === MASTER || !reaches(view.edges, channel.id, key.id));
}

function keyLabel(view, key) {
  if (view.channels.filter(channel => channel.name === key.name).length < 2) return key.name;
  return key.kind === 'bus' ? `${key.name}（バス）` : `${key.name}（トラック ${view.tracks.indexOf(key) + 1}）`;
}

function findChannel(view, kind, id) {
  if (kind === MASTER) return view.master;
  const channel = view.byId.get(id);
  return channel?.kind === kind ? channel : null;
}

function stripForEdit(project, channel) {
  const mix = project.mixer ??= {};
  const strips = channel.kind === 'track' ? (mix.tracks ??= []) : (mix.buses ??= []);
  let strip = strips.find(candidate => candidate.id === channel.id);
  if (!strip) {
    strip = {id: channel.id};
    strips.push(strip);
  }
  return strip;
}

function chainForEdit(project, channel) {
  if (channel.kind === MASTER) {
    const mix = project.mixer ??= {};
    return mix.master ??= [];
  }
  const strip = stripForEdit(project, channel);
  return strip.inserts ??= [];
}

function forgetChannel(mix, list, id) {
  if (mix[list]) mix[list] = mix[list].filter(strip => strip.id !== id);
  const strips = [...(mix.tracks ?? []), ...(mix.buses ?? [])];
  for (const strip of strips) {
    if (list === 'buses' && strip.output === id) delete strip.output;
    if (list === 'buses' && strip.sends) strip.sends = strip.sends.filter(send => send.to !== id);
  }
  const inserts = [...strips.flatMap(strip => strip.inserts ?? []), ...(mix.master ?? [])];
  for (const insert of inserts) {
    if (insert.key === id) delete insert.key;
  }
}

export function removeMixerTrack(project, id) {
  if (!project.mixer) return project;
  const mixer = structuredClone(project.mixer);
  forgetChannel(mixer, 'tracks', id);
  return {...project, mixer};
}

function busName(view, input) {
  const reserved = new Set([MASTER, ...view.byId.keys()]);
  let name = input.trim();
  if (!name) {
    let index = 1;
    while (reserved.has(`バス${index}`)) index++;
    name = `バス${index}`;
  }
  if (!/^[\p{L}\p{N}_.-]{1,96}$/u.test(name)) throw new Error('バス名は文字・数字・ハイフン・下線・ピリオドで入力してください（96文字以内）。');
  if (reserved.has(name)) throw new Error('その名前はチャンネルIDとして使用済みです。');
  return name;
}

function validateNumber(value, {min, max, name}) {
  if (!Number.isFinite(value) || value < min || value > max) {
    throw new Error(`${name}は ${min}〜${max} の数値を入力してください。`);
  }
  return value;
}

function readGain(text, max) {
  const value = text.normalize('NFKC').trim().replace('−', '-');
  if (value === '-∞') return 0;
  if (!/^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$/.test(value)) throw new Error('音量は dB の数値で入力してください。無音は −∞ です。');
  const amount = Number(value);
  if (amount > Math.round(db(max) * 100) / 100) throw new Error(`音量は ${dbText(max)} dB 以下にしてください。`);
  return clamp(10 ** (amount / 20), 0, max);
}

function insertLimit(view, channel, type) {
  if ((channel.strip.inserts?.length ?? 0) >= INSERTS_PER_STRIP) return `このチャンネルのインサートは${INSERTS_PER_STRIP}個までです。`;
  if (view.inserts >= INSERT_LIMIT) return `インサートは全体で${INSERT_LIMIT}個までです。`;
  if (processors[type]?.spatial && view.spatial >= SPATIAL_LIMIT) return `ディレイとリバーブは全体で合計${SPATIAL_LIMIT}個までです。`;
  return '';
}

function sendLimit(view, channel) {
  return (channel.strip.sends?.length ?? 0) >= SENDS_PER_STRIP || view.sends >= SEND_LIMIT;
}

// The host calls this on a cloned draft so each edit is one history entry.
export function applyMixerEdit(project, command) {
  const {action, kind, id, field, value, index} = command;
  const view = describeMixer(project);
  if (action === 'add-bus') {
    if (view.buses.length >= BUS_LIMIT) throw new Error(`バスは${BUS_LIMIT}本までです。`);
    const newId = busName(view, value);
    const mix = project.mixer ??= {};
    (mix.buses ??= []).push({id: newId});
    return;
  }
  const channel = findChannel(view, kind, id);
  if (!channel) throw new Error('このチャンネルは削除されています。');
  const {strip, source} = channel;
  const send = strip.sends?.[index];
  const insert = strip.inserts?.[index];
  switch (action) {
    case 'remove-bus':
      if (kind !== 'bus') throw new Error('削除するバスを選んでください。');
      forgetChannel(project.mixer, 'buses', id);
      return;
    case 'gain': {
      const gain = validateNumber(value, {name: '音量', min: 0, max: kind === MASTER ? 2 : 4});
      if (kind === MASTER) project.masterGain = gain;
      else if ((strip.gain ?? 1) !== gain) stripForEdit(project, channel).gain = gain;
      return;
    }
    case 'strip': {
      const range = stripParameters[field];
      if (kind === MASTER || !Object.hasOwn(stripParameters, field)) throw new Error('この調整は使えません。');
      const amount = validateNumber(value, range);
      if ((strip[field] ?? range.initial) !== amount) stripForEdit(project, channel)[field] = amount;
      return;
    }
    case 'mute': {
      if (kind === MASTER) throw new Error('ミュートするチャンネルを選んでください。');
      if (strip.mute || source?.mute) {
        if (strip.mute) strip.mute = false;
        if (source?.mute) source.mute = false;
      } else stripForEdit(project, channel).mute = true;
      return;
    }
    case 'solo':
      if (!source) throw new Error('ソロにするトラックを選んでください。');
      source.solo = !source.solo;
      return;
    case 'output':
      if (kind === MASTER || (value !== MASTER && !busChoices(view, channel, 'output').some(bus => bus.id === value))) {
        throw new Error('その出力先には接続できません。');
      }
      if ((strip.output ?? MASTER) !== value) stripForEdit(project, channel).output = value;
      return;
    case 'add-send':
    case 'send-target': {
      const adding = action === 'add-send';
      if (kind === MASTER || (adding ? sendLimit(view, channel) : !send) ||
          !busChoices(view, channel, 'send', index).some(bus => bus.id === value)) {
        throw new Error('そのバスには送信できません。');
      }
      if (adding) {
        const target = stripForEdit(project, channel);
        (target.sends ??= []).push({to: value});
      } else send.to = value;
      return;
    }
    case 'send-gain':
    case 'send-pre':
    case 'remove-send':
      if (!send) throw new Error('このセンドは削除されています。');
      if (action === 'send-gain') send.gain = validateNumber(value, sendGain);
      if (action === 'send-pre') send.pre = value === 'pre';
      if (action === 'remove-send') strip.sends.splice(index, 1);
      return;
    case 'add-insert': {
      if (!Object.hasOwn(processors, value)) throw new Error('インサートを選んでください。');
      const limit = insertLimit(view, channel, value);
      if (limit) throw new Error(limit);
      chainForEdit(project, channel).push({type: value, id: command.insertId ?? uid('fx')});
      return;
    }
    case 'insert-key':
      if (!insert || !processors[insert.type]?.keyed || (value && !keyChoices(view, channel, insert.bypass).some(key => key.id === value))) {
        throw new Error('そのサイドチェインは接続できません。');
      }
      if (value) insert.key = value;
      else delete insert.key;
      return;
    case 'insert-parameter': {
      const ranges = insert && processors[insert.type]?.parameters;
      if (!ranges || !Object.hasOwn(ranges, field)) throw new Error('このパラメーターは使えません。');
      insert[field] = validateNumber(value, ranges[field]);
      return;
    }
    case 'insert-bypass':
    case 'remove-insert':
    case 'move-insert': {
      if (!insert) throw new Error('このインサートは削除されています。');
      const chain = strip.inserts;
      if (action === 'insert-bypass') {
        if (insert.bypass && insert.key && !keyChoices(view, channel).some(key => key.id === insert.key)) {
          throw new Error('このインサートを有効にすると接続が循環します。サイドチェインの入力を変更してください。');
        }
        insert.bypass = !insert.bypass;
      }
      if (action === 'remove-insert') chain.splice(index, 1);
      if (action === 'move-insert') {
        if (command.direction !== -1 && command.direction !== 1) throw new Error('移動する向きを指定してください。');
        const next = index + command.direction;
        if (next >= 0 && next < chain.length) [chain[index], chain[next]] = [chain[next], chain[index]];
      }
      return;
    }
    default: throw new Error('このミキサー操作は使えません。');
  }
}

function gainToFader(gain, max) {
  const level = db(gain);
  if (level > 0) return UNITY_FADER + Math.round(level / db(max) * (MAX_FADER - UNITY_FADER));
  return Math.max(0, Math.round((1 - level / METER_FLOOR) * UNITY_FADER));
}

function faderToGain(position, max) {
  if (position <= 0) return 0;
  if (position >= MAX_FADER) return max;
  const level = position > UNITY_FADER
    ? (position - UNITY_FADER) * db(max) / (MAX_FADER - UNITY_FADER)
    : (1 - position / UNITY_FADER) * METER_FLOOR;
  return 10 ** (level / 20);
}

const textForLevel = gain => `${dbText(gain)} dB`;
const panText = amount => amount === 0 ? '中央' : `${amount < 0 ? '左' : '右'} ${decimals(Math.abs(amount) * 100, 0)}%`;

function option(value, label, disabled = false) {
  return `<option value="${escape(value)}"${disabled ? ' disabled' : ''}>${escape(label)}</option>`;
}

function button(action, label, {key = action, title = '', extra = ''} = {}) {
  return `<button type="button" data-mix-action="${action}" data-mix-focus="${escape(key)}"${title ? ` aria-label="${escape(title)}" title="${escape(title)}"` : ''} ${extra}>${escape(label)}</button>`;
}

function control(values, key, value, action, attributes = {}) {
  values.set(key, {value: String(value), attributes});
  return `data-mix-control="${escape(key)}" data-mix-change="${action}"`;
}

function numeric(values, key, range, value, action, field) {
  const binding = control(values, key, value ?? range.initial, action);
  const fieldName = field ? ` data-mix-field="${field}"` : '';
  return `<label class="mx-numeric"><span>${escape(range.name)}</span><span class="mx-number-box">
    <input type="number" min="${range.min}" max="${range.max}" step="${range.step}" ${binding}${fieldName}>
    ${range.unit ? `<span class="mx-unit" aria-hidden="true">${escape(range.unit)}</span><span class="mx-sr">${escape(range.unit)}</span>` : ''}
  </span></label>`;
}

function selectControl(values, key, action, value, options, label) {
  const binding = control(values, key, value, action);
  return `<label class="mx-select"><span>${escape(label)}</span><select ${binding}>${options}</select></label>`;
}

function memberAttrs(channel) {
  return `data-mix-channel="${escape(address(channel.kind, channel.id))}" style="--mx-color:${channel.color}"`;
}

function nameOf(view, id) {
  return id === MASTER ? view.master.name : view.byId.get(id)?.name ?? id;
}

function meterMarkup(key) {
  const bar = name => `<i role="meter" aria-label="${name} ピーク dBFS" aria-valuemin="${METER_FLOOR}" aria-valuemax="0" aria-valuenow="${METER_FLOOR}"></i>`;
  return `<div class="mx-meter" data-mix-meter="${escape(key)}">
    <div class="mx-meter-columns">${bar('L')}${bar('R')}</div><span class="mx-meter-letters" aria-hidden="true">L R</span><output class="mx-peak">—</output>
  </div>`;
}

function renderStrip(values, view, channel, active, project) {
  const {kind, id, name, strip, source} = channel;
  const key = (field) => address(kind, id, field);
  const master = kind === MASTER;
  const gain = master ? project.masterGain ?? 0.8 : strip.gain ?? 1;
  const max = master ? 2 : 4;
  const chain = strip.inserts ?? [];
  const mute = !!(strip.mute || source?.mute);
  const pan = strip.pan ?? 0;
  const output = strip.output ?? MASTER;
  const routing = master ? '最終出力' : `→ ${nameOf(view, output)}`;
  const fx = chain.length ? `${processors[chain[0].type]?.name ?? chain[0].type}${chain.length > 1 ? ` +${chain.length - 1}` : ''}` : '＋ インサート';
  const scale = [max, 1, 10 ** (-12 / 20), 10 ** (-36 / 20), 0].map(point =>
    `<span style="--mx-tick:${gainToFader(point, max) / 10}%">${point === max ? `+${Math.round(db(max))}` : dbText(point)}</span>`).join('');
  return `<article class="mx-strip${active ? ' is-selected' : ''}${mute ? ' is-muted' : ''}" ${memberAttrs(channel)}>
    <div class="mx-strip-title">${button('select', name, {key: key('select'), extra: `class="mx-channel-name" aria-pressed="${active}" title="${escape(name)}"`})}</div>
    <div class="mx-strip-path">${button('route', routing, {key: key('route'), extra: `class="mx-route" title="${escape(routing)}"`})}
      ${button('fx', fx, {key: key('fx'), extra: `class="mx-fx" title="${escape(chain.length ? `${chain.length}個のインサート` : 'インサートを追加')}"`})}
    </div>
    <div class="mx-switches">${master ? '<span>dBFS</span>' :
      `${button('mute', 'M', {key: key('mute'), title: `${name}のミュート`, extra: `aria-pressed="${mute}"`})}
       ${source ? button('solo', 'S', {key: key('solo'), title: `${name}のソロ`, extra: `aria-pressed="${!!source.solo}"`}) : ''}
       ${strip.sends?.length ? `<span title="センド">↗ ${strip.sends.length}</span>` : ''}`}
    </div>
    <div class="mx-fader-area"><div class="mx-scale" aria-hidden="true">${scale}</div>
      <input class="mx-fader" type="range" min="0" max="${MAX_FADER}" step="1" aria-label="${escape(name)}のフェーダー"
        ${control(values, key('fader'), gainToFader(gain, max), 'fader', {'aria-valuetext': textForLevel(gain)})}>
      ${meterMarkup(address(kind, id))}
    </div>
    <label class="mx-gain" title="音量を dB で入力。無音は −∞。"><span class="mx-sr">${escape(name)}の音量</span>
      <input type="text" inputmode="decimal" autocomplete="off" spellcheck="false" ${control(values, key('gain'), dbText(gain), 'gain')}><span>dB</span></label>
    <label class="mx-pan">${master ? '<span class="mx-output-label">L / R</span>' : `<span>定位</span>
      <input type="range" min="-1" max="1" step="0.01" aria-label="${escape(name)}の定位"
        ${control(values, key('pan'), pan, 'strip', {'aria-valuetext': panText(pan)})} data-mix-field="pan">`}</label>
  </article>`;
}

function createBoard(values, view, active, project) {
  const strip = channel => renderStrip(values, view, channel, channel === active, project);
  return `<div class="mx-scroll"><div class="mx-strip-groups">
    <section class="mx-lane mx-lane-tracks" aria-label="トラック"><h3>トラック</h3><div class="mx-strip-row">
      ${view.tracks.map(strip).join('') || '<p class="mx-empty-tracks">編曲でトラックを追加できます。</p>'}
    </div></section>
    ${view.buses.length ? `<section class="mx-lane mx-lane-buses" aria-label="バス"><h3>バス</h3><div class="mx-strip-row">${view.buses.map(strip).join('')}</div></section>` : ''}
  </div></div>
  <section class="mx-lane mx-lane-master" aria-label="出力"><h3>出力</h3><div class="mx-strip-row">${strip(view.master)}</div></section>`;
}

function routePanel(values, view, channel, confirming) {
  const {kind, id, strip, source} = channel;
  const key = (...tail) => address(kind, id, ...tail);
  const mainOutput = option(MASTER, view.master.name) + busChoices(view, channel, 'output').map(bus => option(bus.id, bus.name)).join('');
  const available = busChoices(view, channel, 'send');
  const limit = sendLimit(view, channel);
  const list = (strip.sends ?? []).map((send, index) => {
    const choices = busChoices(view, channel, 'send', index).map(bus => option(bus.id, bus.name)).join('');
    return `<div class="mx-send" data-mix-index="${index}">
      <div class="mx-send-top">${selectControl(values, key('send', index, 'target'), 'send-target', send.to, choices, '送信先')}
        ${button('remove-send', '×', {key: key('send', index, 'remove'), title: `${nameOf(view, send.to)}へのセンドを削除`})}</div>
      <div class="mx-parameter-grid">
        ${numeric(values, key('send', index, 'gain'), sendGain, send.gain, 'send-gain')}
        ${selectControl(values, key('send', index, 'pre'), 'send-pre', send.pre ? 'pre' : 'post', option('post', 'フェーダー後') + option('pre', 'フェーダー前'), '分岐位置')}
      </div>
    </div>`;
  }).join('');
  const sources = view.channels.flatMap(item => {
    const direct = (item.strip.output ?? MASTER) === id;
    const send = kind === 'bus' && item.strip.sends?.some(candidate => candidate.to === id);
    if (!direct && !send) return [];
    return [`<li ${memberAttrs(item)}>${button('route', item.name, {key: key('source', item.id), extra: `title="${escape(item.name)}"`})}<span>${direct ? '直結' : 'センド'}</span></li>`];
  });
  const incoming = `<section class="mx-detail-section"><h4>入力</h4>${sources.length ? `<ul class="mx-inputs">${sources.join('')}</ul>` : '<p class="mx-note">接続された入力がありません。</p>'}</section>`;
  if (kind === MASTER) return `<div class="mx-signal">入力 <b>→</b> インサート <b>→</b> 出力音量</div>${incoming}`;
  return `<div class="mx-signal">${source ? 'トラック音源' : 'バス入力'} <b>→</b> インサート <b>→</b> フェーダー</div>
    <section class="mx-detail-section"><h4>出力</h4>
      ${selectControl(values, key('output'), 'output', strip.output ?? MASTER, mainOutput, '行き先')}
      <div class="mx-parameter-grid">${numeric(values, key('pan-value'), stripParameters.pan, strip.pan, 'strip', 'pan')}
        ${numeric(values, key('width'), stripParameters.width, strip.width, 'strip', 'width')}</div>
    </section>
    ${kind === 'bus' ? incoming : ''}
    <section class="mx-detail-section"><h4>センド</h4>${list}
      ${available.length && !limit ? selectControl(values, key('add-send'), 'add-send', '', option('', '＋ センドを追加…') + available.map(bus => option(bus.id, bus.name)).join(''), '送信先を追加') :
        `<p class="mx-note">${limit ? 'センドが上限に達しています。' : view.buses.length ? '追加できる送信先がありません。' : 'バスを追加すると、ここから音を送れます。'}</p>`}
      ${list ? '<p class="mx-note">フェーダー前のセンドはインサート後から分岐します。</p>' : ''}
    </section>
    ${kind === 'bus' ? `<div class="mx-bus-delete">${confirming ? `<p>このバスへの直結はマスターへ戻ります。センドとサイドチェインの接続は解除されます。</p>
      <div>${button('cancel-delete-bus', '戻る')}${button('remove-bus', 'バスを削除', {extra: 'class="mx-danger"'})}</div>` :
      button('ask-delete-bus', 'バスを削除…', {extra: 'class="mx-danger"'})}</div>` : ''}`;
}

const insertIdentity = (insert, index) => insert.id ?? index;

function insertPanel(values, view, channel, openInsert) {
  const {kind, id, strip} = channel;
  const key = (...tail) => address(kind, id, 'insert', ...tail);
  const chain = strip.inserts ?? [];
  const rows = chain.map((insert, index) => {
    const spec = processors[insert.type];
    const identity = insertIdentity(insert, index);
    const active = openInsert === identity;
    const name = spec?.name ?? insert.type;
    const params = active ? Object.entries(spec?.parameters ?? {}).map(([field, range]) =>
      numeric(values, key(identity, field), range, insert[field], 'insert-parameter', field)).join('') : '';
    const keys = active && spec?.keyed ? selectControl(values, key(identity, 'key'), 'insert-key', insert.key ?? '',
      option('', '自身の音で検出') + keyChoices(view, channel, insert.bypass).map(item => option(item.id, keyLabel(view, item))).join(''), 'サイドチェイン') : '';
    return `<li class="mx-insert${insert.bypass ? ' is-bypassed' : ''}" data-mix-index="${index}">
      <div class="mx-insert-bar">
        ${button('insert-bypass', '⏻', {key: key(identity, 'bypass'), title: `${name}のバイパス`, extra: `aria-pressed="${!!insert.bypass}" class="mx-bypass"`})}
        ${button('expand-insert', name, {key: key(identity, 'expand'), extra: `class="mx-insert-name" aria-expanded="${active}"`})}
        ${button('move-insert', '↑', {key: key(identity, 'up'), title: `${name}を前へ`, extra: `data-mix-direction="-1"${index === 0 ? ' disabled' : ''}`})}
        ${button('move-insert', '↓', {key: key(identity, 'down'), title: `${name}を後ろへ`, extra: `data-mix-direction="1"${index === chain.length - 1 ? ' disabled' : ''}`})}
        ${button('remove-insert', '×', {key: key(identity, 'remove'), title: `${name}を削除`})}
      </div>
      ${active ? `<div class="mx-insert-controls">${keys}<div class="mx-parameter-grid">${params}</div></div>` : ''}
    </li>`;
  }).join('');
  const limit = insertLimit(view, channel);
  return `${rows ? `<ol class="mx-chain" aria-label="インサート処理順">${rows}</ol>` : '<p class="mx-note mx-empty-fx">インサートを追加すると、上から順に処理します。</p>'}
    ${limit ? `<p class="mx-note">${escape(limit)}</p>` : selectControl(values, key('add'), 'add-insert', '',
      option('', '＋ インサートを追加…') + Object.entries(processors).map(([type, spec]) => option(type, spec.name, !!insertLimit(view, channel, type))).join(''), 'エフェクトを追加')}`;
}

function createEditor(values, view, channel, panel, openInsert, confirming) {
  const inserts = channel.strip.inserts?.length ?? 0;
  return `<div class="mx-editor-body" ${memberAttrs(channel)}>
    <header class="mx-editor-title"><h3 title="${escape(channel.name)}">${escape(channel.name)}</h3></header>
    <div class="mx-tabs" role="group" aria-label="チャンネル設定">
      ${button('route', '経路とセンド', {extra: `aria-pressed="${panel === 'route'}"`})}
      ${button('fx', `インサート ${inserts}`, {extra: `aria-pressed="${panel === 'fx'}"`})}
    </div>
    <div class="mx-detail">${panel === 'route' ? routePanel(values, view, channel, confirming) : insertPanel(values, view, channel, openInsert)}</div>
  </div>`;
}

function measuredPeaks(status) {
  const result = new Map();
  if (!status?.engine?.available) return result;
  const add = (kind, id, pair) => {
    if (Array.isArray(pair) && pair.length === 2 && pair.every(value => Number.isFinite(value) && value >= 0)) {
      result.set(address(kind, id), pair);
    }
  };
  const {trackIds, trackPeaks, busIds, busPeaks} = status.engine;
  for (const [kind, ids, peaks] of [['track', trackIds, trackPeaks], ['bus', busIds, busPeaks]]) {
    if (Array.isArray(ids) && Array.isArray(peaks) && ids.length === peaks.length) {
      ids.forEach((id, index) => add(kind, id, peaks[index]));
    }
  }
  add(MASTER, MASTER, [status.peakL, status.peakR]);
  return result;
}

const editLabels = {
  'add-bus': 'バスを追加', 'remove-bus': 'バスを削除', gain: 'ミックス音量を変更', strip: 'チャンネルの定位・幅を変更',
  mute: 'チャンネルのミュートを変更', solo: 'トラックのソロを変更', output: '出力先を変更',
  'add-send': 'センドを追加', 'remove-send': 'センドを削除', 'send-target': '送信先を変更',
  'send-gain': '送信量を変更', 'send-pre': 'センドの分岐位置を変更',
  'add-insert': 'インサートを追加', 'remove-insert': 'インサートを削除', 'move-insert': 'インサートを並べ替え',
  'insert-key': 'サイドチェインを変更', 'insert-bypass': 'バイパスを変更', 'insert-parameter': 'エフェクトを調整',
};

export function mountMixer(root, {project, selectedTrack, selectTrack, edit, notice, close}) {
  root.setAttribute('aria-label', 'ミキサー');
  root.innerHTML = `<header class="mx-toolbar"><h2>ミキサー</h2><span class="mx-meter-status" data-mix-meter-status>ピーク未取得</span>
    <form class="mx-add-bus" data-mix-new-bus><label><span class="mx-sr">新しいバスの名前</span>
      <input type="text" placeholder="バス名" autocomplete="off"></label><button type="submit">＋ バスを追加</button></form>
    ${button('close', '編曲へ戻る', {extra: 'class="mx-back"'})}</header>
    <div class="mx-body"><div class="mx-board" aria-label="チャンネルストリップ"></div><aside class="mx-editor" aria-label="チャンネル設定"></aside></div>`;
  const board = root.querySelector('.mx-board');
  const editor = root.querySelector('.mx-editor');
  const statusText = root.querySelector('[data-mix-meter-status]');
  const addForm = root.querySelector('[data-mix-new-bus]');
  const busInput = addForm.querySelector('input');
  const busSubmit = addForm.querySelector('button');
  const owner = root.ownerDocument;
  const markup = new Map();
  const alignMaster = scroll => board.style.setProperty('--mx-board-scrollbar', `${scroll.offsetHeight - scroll.clientHeight}px`);
  const sizeObserver = new owner.defaultView.ResizeObserver(([{target}]) => alignMaster(target));
  let values = new Map();
  let meters = [];
  let selection, previousTrack, previousProject, displayedChannel, displayedKey;
  let panel = 'route', openInsert, confirming = false, status;

  function replace(slot, html) {
    if (markup.get(slot) === html) return false;
    const active = owner.activeElement;
    const focus = slot.contains(active) ? active.dataset.mixFocus ?? active.dataset.mixControl : null;
    const oldScroll = slot.querySelector('.mx-scroll')?.scrollLeft ?? 0;
    const oldTop = slot.scrollTop;
    slot.innerHTML = html;
    markup.set(slot, html);
    const scroll = slot.querySelector('.mx-scroll');
    if (scroll) scroll.scrollLeft = oldScroll;
    slot.scrollTop = oldTop;
    if (focus) {
      const anchor = [...slot.querySelectorAll('[data-mix-focus],[data-mix-control]')]
        .find(element => (element.dataset.mixFocus ?? element.dataset.mixControl) === focus);
      const available = anchor?.disabled ? anchor.closest('.mx-insert')?.querySelector('.mx-insert-name') : anchor;
      available?.focus({preventScroll: true});
    }
    return true;
  }

  function syncControls() {
    for (const element of root.querySelectorAll('[data-mix-control]')) {
      const data = values.get(element.dataset.mixControl);
      if (!data) continue;
      if (element.value !== data.value) element.value = data.value;
      for (const [name, value] of Object.entries(data.attributes)) element.setAttribute(name, value);
    }
  }

  function drawMeters() {
    if (root.hidden) return;
    const levels = measuredPeaks(status);
    let present = false;
    for (const {key, bars, output} of meters) {
      const pair = levels.get(key);
      if (pair) present = true;
      bars.forEach((bar, index) => {
        const amount = pair?.[index] ?? 0;
        const level = clamp(db(amount), METER_FLOOR, 0);
        bar.style.setProperty('--mx-level', `${(level - METER_FLOOR) / -METER_FLOOR * 100}%`);
        bar.classList.toggle('is-clipping', amount >= 1);
        bar.setAttribute('aria-valuenow', level.toFixed(1));
        bar.setAttribute('aria-valuetext', pair ? `${dbText(amount)} dBFS` : '未取得');
      });
      output.textContent = pair ? dbText(Math.max(...pair)) : '—';
      output.classList.toggle('is-clipping', !!pair && Math.max(...pair) >= 1);
    }
    statusText.textContent = present ? '実測ピーク / dBFS' : 'ピーク未取得';
    statusText.classList.toggle('is-live', present);
  }

  function reveal(channel) {
    if (channel.kind === MASTER || root.hidden) return;
    const scroll = board.querySelector('.mx-scroll');
    const selected = scroll.querySelector('.is-selected');
    if (!selected) return;
    const frame = scroll.getBoundingClientRect();
    const strip = selected.getBoundingClientRect();
    if (strip.left < frame.left) scroll.scrollLeft += strip.left - frame.left;
    else if (strip.right > frame.right) scroll.scrollLeft += strip.right - frame.right;
  }

  function render() {
    const nextProject = project();
    const track = selectedTrack();
    const nextView = describeMixer(nextProject);
    if (nextProject.id !== previousProject || track !== previousTrack) {
      selection = undefined;
      previousProject = nextProject.id;
      previousTrack = track;
    }
    const channel = selection && findChannel(nextView, ...selection) || nextView.byId.get(track) || nextView.channels[0] || nextView.master;
    const nextKey = address(channel.kind, channel.id);
    if (nextKey !== displayedKey) {
      openInsert = undefined;
      confirming = false;
      editor.scrollTop = 0;
    }
    displayedChannel = channel;
    values = new Map();
    if (replace(board, createBoard(values, nextView, channel, nextProject))) {
      const scroll = board.querySelector('.mx-scroll');
      sizeObserver.disconnect();
      alignMaster(scroll);
      sizeObserver.observe(scroll);
      meters = [...board.querySelectorAll('[data-mix-meter]')].map(element => ({key: element.dataset.mixMeter,
        bars: [...element.querySelectorAll('i')], output: element.querySelector('output')}));
    }
    replace(editor, createEditor(values, nextView, channel, panel, openInsert, confirming));
    syncControls();
    busInput.disabled = busSubmit.disabled = nextView.buses.length >= BUS_LIMIT;
    busSubmit.title = busSubmit.disabled ? `バスは${BUS_LIMIT}本までです。` : '空欄なら連番の名前がつきます';
    if (nextKey !== displayedKey) reveal(channel);
    displayedKey = nextKey;
    drawMeters();
  }

  function choose(channel, nextPanel = panel) {
    const kind = channel.kind;
    const changedPanel = nextPanel !== panel;
    panel = nextPanel;
    if (changedPanel) editor.scrollTop = 0;
    selection = kind === 'track' ? undefined : [kind, channel.id];
    if (kind === 'track' && selectedTrack() !== channel.id) selectTrack(channel.id);
    render();
  }

  function commit(command) {
    try {
      edit(editLabels[command.action], draft => applyMixerEdit(draft, command));
      return true;
    } catch (error) {
      notice(error.message, true);
      return false;
    } finally {
      render();
    }
  }

  function context(element) {
    const info = element.closest('[data-mix-channel]');
    if (!info) return displayedChannel;
    const [kind, id] = JSON.parse(info.dataset.mixChannel);
    return findChannel(describeMixer(project()), kind, id);
  }

  root.addEventListener('click', event => {
    const target = event.target.closest('[data-mix-action]');
    if (!target || target.disabled) return;
    const action = target.dataset.mixAction;
    if (action === 'close') { close(); return; }
    const channel = context(target);
    if (!channel) return;
    const {kind, id, strip} = channel;
    const index = Number(target.closest('[data-mix-index]')?.dataset.mixIndex);
    if (action === 'select' || action === 'route' || action === 'fx') {
      choose(channel, action === 'select' ? panel : action);
    } else if (action === 'expand-insert') {
      const identity = insertIdentity(strip.inserts[index], index);
      openInsert = openInsert === identity ? undefined : identity;
      render();
    } else if (action === 'ask-delete-bus' || action === 'cancel-delete-bus') {
      confirming = action === 'ask-delete-bus';
      render();
      editor.querySelector(confirming ? '[data-mix-action="cancel-delete-bus"]' : '[data-mix-action="ask-delete-bus"]')?.focus();
    } else {
      const direction = Number(target.dataset.mixDirection);
      const insert = strip.inserts?.[index];
      if (action === 'move-insert' && insert && openInsert === insertIdentity(insert, index)) {
        openInsert = insertIdentity(insert, index + direction);
      }
      commit({action, kind, id, index, direction});
    }
  });

  root.addEventListener('input', event => {
    const target = event.target;
    if (target.dataset.mixChange === 'fader') {
      const channel = context(target);
      if (!channel) return;
      const gain = faderToGain(target.valueAsNumber, channel.kind === MASTER ? 2 : 4);
      target.setAttribute('aria-valuetext', textForLevel(gain));
      target.closest('.mx-strip').querySelector('.mx-gain input').value = dbText(gain);
    } else if (target.type === 'range' && target.dataset.mixField === 'pan') {
      target.setAttribute('aria-valuetext', panText(target.valueAsNumber));
    }
  });

  root.addEventListener('change', event => {
    const target = event.target;
    let action = target.dataset.mixChange;
    if (!action) return;
    if (target.value === values.get(target.dataset.mixControl)?.value) return;
    const channel = context(target);
    if (!channel) return;
    const {kind, id} = channel;
    const field = target.dataset.mixField;
    const index = Number(target.closest('[data-mix-index]')?.dataset.mixIndex);
    const max = kind === MASTER ? 2 : 4;
    let value = ['range', 'number'].includes(target.type) ? target.valueAsNumber : target.value;
    try {
      if (action === 'fader') {
        value = faderToGain(value, max);
        action = 'gain';
      } else if (action === 'gain') value = readGain(target.value, max);
    } catch (error) {
      notice(error.message, true);
      syncControls();
      return;
    }
    if (['add-send', 'add-insert'].includes(action) && !value) return;
    const insertId = action === 'add-insert' ? uid('fx') : undefined;
    if (insertId) openInsert = insertId;
    commit({action, kind, id, value, index, field, insertId});
  });

  addForm.addEventListener('submit', event => {
    event.preventDefault();
    try {
      const id = busName(describeMixer(project()), busInput.value);
      if (commit({action: 'add-bus', value: id})) {
        busInput.value = '';
        const bus = findChannel(describeMixer(project()), 'bus', id);
        if (bus) choose(bus, 'route');
      }
    } catch (error) {
      notice(error.message, true);
    }
  });

  root.addEventListener('keydown', event => {
    if (event.ctrlKey || event.metaKey || event.altKey) return;
    // Keep the arrangement's shortcuts out of the mixer's native controls.
    event.stopPropagation();
    if (event.key === 'Enter' && event.target.matches('input[data-mix-control]:not([type="range"])')) {
      event.preventDefault();
      event.target.dispatchEvent(new Event('change', {bubbles: true}));
    }
    if (event.key === 'Escape' && confirming) {
      confirming = false;
      render();
    }
  });

  return {render, update(next) { status = next; drawMeters(); }};
}
