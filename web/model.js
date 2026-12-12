import {addBeat,subBeat,compareBeat,limitBeat,gridBeat,beatAt,withBeats,endBeat} from './beats.js';

export const INSTRUMENTS = [
  ['bass', 'ベース'], ['pad', 'パッド'], ['bell', 'ベル'], ['lead', 'リード'],
  ['pluck', 'プラック'], ['kick', 'キック'], ['snare', 'スネア'], ['hat', 'ハット'], ['sample', 'サンプル'],
  ['wobble', 'グロウル'], ['synth', 'シンセ'], ['choir', '合唱'], ['bowed', '擦弦'], ['glass', '弓奏ガラス'],
  ['piano', 'ピアノ'], ['fracture', 'フラクチャー'],
];
export const DEFAULT_WOBBLE_RATE = 2;
export const COLORS = ['#79d9cc', '#fcac8a', '#9baafa', '#e2a4de', '#a4cf87', '#f08f9a', '#ecc677', '#81bcf7'];
export const clone = value => structuredClone(value);
export const clamp = (value, low, high) => Math.max(low, Math.min(high, value));
export const snap = (value, step) => step > 0 ? Math.round(value / step) * step : value;
export const uid = prefix => `${prefix}-${globalThis.crypto?.randomUUID?.() ?? `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`}`;
export const number = (value, fallback = 0) => Number.isFinite(Number(value)) ? Number(value) : fallback;

export function makeTrack(index = 0, instrument = 'pluck') {
  const label = INSTRUMENTS.find(([id]) => id === instrument)?.[1] ?? instrument;
  const patch = {attack: 0.015, release: 0.4, cutoff: 8000, resonance: 0.1, tone: 0.5,
    delaySend: 0.15, delayBeats: 0.75, delayFeedback: 0.3};
  if (instrument === 'wobble') Object.assign(patch, {
    attack: 0.006, release: 0.13, cutoff: 4200, resonance: 0.65, tone: 0.62,
    delaySend: 0, wobbleRate: DEFAULT_WOBBLE_RATE,
  });
  if (instrument === 'synth') Object.assign(patch, {
    attack: 0.008, release: 0.17, cutoff: 7200, resonance: 0.2,
    delaySend: 0, wobbleRate: DEFAULT_WOBBLE_RATE,
  });
  return {id: uid('track'), name: label, color: COLORS[index % COLORS.length], instrument,
    gain: 0.65, pan: 0, mute: false, solo: false, assetId: null, patch, automation: []};
}

export function blankProject() {
  const track = makeTrack();
  return {schemaVersion: 1, id: uid('project'), name: '名前のない曲', tempo: 108, beatsPerBar: 4,
    lengthBeats: 64, masterGain: 0.8, loop: {enabled: false, start: 0, end: 16},
    tuning: {divisions: 12, referenceHz: 440, root: 60, scale: [0, 2, 3, 5, 7, 8, 10]},
    tracks: [track], patterns: [], clips: [], assets: []};
}

export function makePattern(length = 16) {
  return withBeats({id: uid('pattern'), name: '新しい音型', notes: [], generator: null, transforms: []},{length});
}

export function makeClip(trackId, pattern, start = 0) {
  return withBeats({id: uid('clip'), trackId, patternId: pattern.id, transpose: 0, gain: 1},{start,length:beatAt(pattern,'length')});
}

export function editTrack(project, trackId, changes) {
  return {...project, tracks: project.tracks.map(t => t.id === trackId ? {...t, ...changes} : t)};
}

export function editPattern(project, patternId, changes) {
  return {...project, patterns: project.patterns.map(p => p.id === patternId ? {...p, ...changes} : p)};
}

export function editClip(project, clipId, changes) {
  return {...project, clips: project.clips.map(c => c.id === clipId ? {...c, ...changes} : c)};
}

export function moveClip(project, clipId, start, trackId, quantum = 0.25) {
  const clip = project.clips.find(c => c.id === clipId);
  if (!clip || !project.tracks.some(t => t.id === trackId)) return project;
  const latest=subBeat(beatAt(project,'lengthBeats'),beatAt(clip,'length'));
  const next=withBeats({...clip,trackId},{start:limitBeat(gridBeat(start,quantum),0,latest)});
  return {...project,clips:project.clips.map(c=>c===clip?next:c)};
}

export function resizeClip(project, clipId, length, quantum = 0.25) {
  const clip = project.clips.find(c => c.id === clipId);
  if (!clip) return project;
  const remaining = subBeat(beatAt(project,'lengthBeats'),beatAt(clip,'start'));
  const minimum=limitBeat(gridBeat(Math.max(quantum,.0625),quantum),0,remaining);
  const next=withBeats(clip,{length:limitBeat(gridBeat(length,quantum),minimum,remaining)});
  return {...project,clips:project.clips.map(c=>c===clip?next:c)};
}

function independentSource(pattern, clip, resolved, suffix) {
  const edited = clip.edits?.length;
  const generated = pattern.generator || pattern.transforms?.length;
  if (edited && generated && !resolved) throw new Error('生成を待ってから独立させてください');
  const source = edited && generated
    ? withBeats({...pattern,generator:null,transforms:[],notes:resolved.notes},{length:beatAt(resolved,'length')})
    : pattern;
  const copy = {...clone(source), id:uid('pattern'), name:source.name+suffix};
  const ids = new Map();
  copy.notes = copy.notes.map(note=>{
    const id = uid('note');
    ids.set(note.id,id);
    return {...note,id};
  });
  if (!edited) return {copy,clip};
  const rekey = id => {
    const split = id.lastIndexOf('/');
    const key = ids.get(id.slice(0,split));
    if (!key) throw new Error('配置だけの変更に対応する音がありません。変更を解除するか、元に戻してください');
    return key + id.slice(split);
  };
  const edits = clip.edits.map(edit=>{
    if (edit.omit) return {omit:rekey(edit.omit)};
    if (edit.override) return {override:{...edit.override,id:rekey(edit.override.id)}};
    return edit;
  });
  return {copy,clip:{...clip,edits}};
}

export function duplicateClip(project, clipId, independent = false, resolved) {
  const original = project.clips.find(c => c.id === clipId);
  if (!original) return {project, clipId: null};
  let patterns = project.patterns, source = original;
  let patternId = original.patternId;
  if (independent) {
    const originalPattern = patterns.find(p => p.id === patternId);
    if (!originalPattern) return {project, clipId: null};
    const {copy,clip} = independentSource(originalPattern,original,resolved,' のコピー');
    source = clip;
    patterns = [...patterns, copy]; patternId = copy.id;
  }
  const latest=subBeat(beatAt(project,'lengthBeats'),beatAt(original,'length'));
  const copy = withBeats({...source,id:uid('clip'),patternId},{start:limitBeat(endBeat(original),0,latest)});
  return {project: {...project, patterns, clips: [...project.clips, copy]}, clipId: copy.id};
}

export function detachClip(project, clipId, resolved) {
  const clip = project.clips.find(c => c.id === clipId);
  const pattern = project.patterns.find(p => p.id === clip?.patternId);
  if (!pattern) return project;
  const {copy,clip:source} = independentSource(pattern,clip,resolved,'・独立');
  return {...project, patterns: [...project.patterns, copy], clips: project.clips.map(c => c.id === clipId ? {...source, patternId: copy.id} : c)};
}

export function removeTrack(project, trackId) {
  return {...project, tracks: project.tracks.filter(t => t.id !== trackId), clips: project.clips.filter(c => c.trackId !== trackId)};
}

export function reorderTrack(project, trackId, direction) {
  const index = project.tracks.findIndex(t => t.id === trackId);
  const next = clamp(index + direction, 0, project.tracks.length - 1);
  if (index < 0 || index === next) return project;
  const tracks = [...project.tracks];
  [tracks[index], tracks[next]] = [tracks[next], tracks[index]];
  return {...project, tracks};
}

export function moveNotes(project, patternId, noteIds, beatDelta, pitchDelta, quantum = 0.25, pitchStep = 1) {
  const pattern = project.patterns.find(p => p.id === patternId);
  if (!pattern || pattern.generator || pattern.transforms.length) return project;
  const ids = new Set(noteIds), selected = pattern.notes.filter(n => ids.has(n.id));
  if (!selected.length) return project;
  let delta=0;
  if (beatDelta) {
    let left=beatAt(pattern,'length'), right=0;
    for (const note of selected) {
      const start=beatAt(note,'start'), end=endBeat(note,'duration');
      if (compareBeat(start,left)<0) left=start;
      if (compareBeat(end,right)>0) right=end;
    }
    delta=limitBeat(gridBeat(beatDelta,quantum),subBeat(0,left),subBeat(beatAt(pattern,'length'),right));
  }
  const pitch = clamp(snap(pitchDelta, pitchStep), -Math.min(...selected.map(n => n.pitch)), 127 - Math.max(...selected.map(n => n.pitch)));
  return editPattern(project, patternId, {notes: pattern.notes.map(n => ids.has(n.id)
    ? withBeats({...n,pitch:n.pitch+pitch},{start:addBeat(beatAt(n,'start'),delta)}) : n)});
}

export function resizeNote(project, patternId, noteId, duration, quantum = 0.25) {
  const pattern = project.patterns.find(p => p.id === patternId);
  if (!pattern || pattern.generator || pattern.transforms.length) return project;
  return editPattern(project, patternId, {notes: pattern.notes.map(n => {
    if(n.id!==noteId)return n;
    const max=subBeat(beatAt(pattern,'length'),beatAt(n,'start'));
    const min=limitBeat(gridBeat(Math.max(quantum,.03125),quantum),0,max);
    return withBeats(n,{duration:limitBeat(gridBeat(duration,quantum),min,max)});
  })});
}

export function adjustVelocity(project, patternId, noteIds, delta) {
  const pattern=project.patterns.find(p=>p.id===patternId);
  if (!pattern || pattern.generator || pattern.transforms.length || !Number.isFinite(delta)) return project;
  const selected=new Set(noteIds);
  return editPattern(project,patternId,{notes:pattern.notes.map(n=>selected.has(n.id)
    ? {...n,velocity:clamp(Number((n.velocity+delta).toFixed(5)),.01,1)} : n)});
}

export function removeNotes(project, patternId, noteIds) {
  const pattern = project.patterns.find(p => p.id === patternId);
  if (!pattern || pattern.generator || pattern.transforms.length) return project;
  const ids = new Set(noteIds);
  return editPattern(project, patternId, {notes: pattern.notes.filter(n => !ids.has(n.id))});
}

export function putAutomation(project, trackId, parameter, points) {
  const track = project.tracks.find(t => t.id === trackId);
  if (!track) return project;
  const unique = new Map(points.map(point => [beatAt(point,'beat'),point]));
  const lane = {parameter, points:[...unique.values()].sort((a,b)=>compareBeat(beatAt(a,'beat'),beatAt(b,'beat')))};
  return editTrack(project, trackId, {automation: [...track.automation.filter(a => a.parameter !== parameter), lane]});
}

export class History {
  constructor(project, limit = 80) { this.present = project; this.past = []; this.future = []; this.limit = limit; }
  commit(project, label = '編集') {
    if (JSON.stringify(project) === JSON.stringify(this.present)) return false;
    this.past = [...this.past.slice(-(this.limit - 1)), {project: this.present, label}];
    this.present = project; this.future = []; return true;
  }
  undo() {
    const entry = this.past.at(-1); if (!entry) return null;
    this.future = [{project: this.present, label: entry.label}, ...this.future];
    this.past = this.past.slice(0, -1); this.present = entry.project; return entry.label;
  }
  redo() {
    const entry = this.future[0]; if (!entry) return null;
    this.past = [...this.past, {project: this.present, label: entry.label}];
    this.future = this.future.slice(1); this.present = entry.project; return entry.label;
  }
}

export function pitchLabel(pitch) {
  const nearest = Math.round(pitch), offset = pitch - nearest;
  return `${['C', 'C♯', 'D', 'D♯', 'E', 'F', 'F♯', 'G', 'G♯', 'A', 'A♯', 'B'][((nearest % 12) + 12) % 12]}${Math.floor(nearest / 12) - 1}${Math.abs(offset) > 0.0001 ? `${offset > 0 ? '+' : ''}${(offset * 100).toFixed(0)}¢` : ''}`;
}

export function beatLabel(beat, beatsPerBar = 4) {
  const bar = Math.floor(Math.max(0, beat) / beatsPerBar) + 1;
  const within = Math.max(0, beat) % beatsPerBar;
  return `${String(bar).padStart(2, '0')} : ${String(Math.floor(within) + 1).padStart(2, '0')} : ${String(Math.floor((within % 1) * 100)).padStart(2, '0')}`;
}
