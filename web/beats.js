// The API can return "7/24" wherever a Beat appears. Keep the literal on its
// owner so that cloning, reordering, independent copies and undo all carry it.
// Only the numeric projection is used to draw, measure or interpolate.
export function decimal(value) {
  if (typeof value !== 'string' || !value.includes('/')) return Number(value);
  const [a,b] = value.split('/');
  const simple=Number(a)/Number(b);
  if (Number.isFinite(simple) && Number.isFinite(Number(b))) return simple;
  // Very large reduced fractions can exceed Number's range on both sides.
  const numerator=a.replace(/^-/,'');
  const scale=Math.max(0,numerator.length-16)-Math.max(0,b.length-16);
  return (a.startsWith('-')?-1:1)*Number(numerator.slice(0,16))/Number(b.slice(0,16))*10**scale;
}

function ratio(value) {
  const text=String(value);
  if (text.includes('/')) return text.split('/').map(BigInt);
  const [base,exponent='0']=text.split(/e/i);
  const [integer,fraction='']=base.split('.');
  const scale=fraction.length-Number(exponent);
  const n=BigInt(integer+fraction);
  return scale>=0 ? [n,10n**BigInt(scale)] : [n*10n**BigInt(-scale),1n];
}

function reduced(n,d) {
  if (d<=0n) throw new Error('分母には正の整数を指定してください');
  let x=n<0n?-n:n,y=d;
  while (y) [x,y]=[y,x%y];
  const a=n/x, b=d/x, number=Number(a)/Number(b);
  if (Number.isFinite(number)) {
    const [p,q]=ratio(number);
    if (p*b===a*q) return number;
  }
  return `${a}/${b}`;
}

export function readBeat(text) {
  const raw=String(text).trim();
  if (raw.length>2049 || !/^(?:(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d{1,3})?|\d+\/[1-9]\d*)$/.test(raw)
      || !Number.isFinite(decimal(raw)) || raw.split('/').some(part=>part.length>1024)) {
    throw new Error('拍は 0.5 や 2/3 のように入力してください');
  }
  return reduced(...ratio(raw));
}

// Current Aya writers emit fractions for values that cannot pass through a
// Number. Also preserve long decimal literals from hand-written older files
// when the browser exposes the token to the standard JSON reviver.
export function parseProjectFile(text) {
  return JSON.parse(text,(key,value,context)=>{
    if (typeof value!=='number' || !context?.source || value<0) return value;
    const raw=context.source;
    if (!['beat','start','end','duration','length','lengthBeats'].includes(key) || raw===String(value))return value;
    return readBeat(raw);
  });
}

export function addBeat(left,right,sign=1) {
  if (Number.isInteger(left) && Number.isInteger(right)) return left+sign*right;
  const [a,b]=ratio(left), [c,d]=ratio(right);
  return reduced(a*d+BigInt(sign)*b*c,b*d);
}
export const subBeat=(left,right)=>addBeat(left,right,-1);
export function scaleBeat(value,n,d) {
  const [a,b]=ratio(value);
  return reduced(a*BigInt(n),b*BigInt(d));
}
export function compareBeat(left,right) {
  if (typeof left==='number' && typeof right==='number') return left-right;
  const [a,b]=ratio(left), [c,d]=ratio(right);
  return Number(a*d-b*c);
}
export function limitBeat(value,min,max) {
  return compareBeat(value,min)<0 ? min : compareBeat(value,max)>0 ? max : value;
}

// Only assign a tuplet when the musician explicitly uses its grid.
export function gridBeat(value,step) {
  if (!step) return value;
  value=decimal(value);
  const parts=Math.round(1/step);
  if (parts<1 || Math.abs(parts*step-1)>1e-12) return Math.round(value/step)*step;
  return reduced(BigInt(Math.round(value*parts)),BigInt(parts));
}

export function beatAt(owner,key) {
  const original=owner?._fractions?.[key];
  return original && decimal(original)===owner[key] ? original : owner[key];
}

export function withBeats(owner,values) {
  const next={...owner}, fractions={...owner._fractions};
  for (const [key,value] of Object.entries(values)) {
    if (typeof value==='string') fractions[key]=value;
    else delete fractions[key];
    next[key]=decimal(value);
  }
  if (Object.keys(fractions).length) next._fractions=fractions;
  else delete next._fractions;
  return next;
}

export function endBeat(owner,duration='length') {
  return addBeat(beatAt(owner,'start'),beatAt(owner,duration));
}

// Hydrate fresh, validated responses only. Occurrence edits and the conductor
// already use their wire values directly. Leave assets and IDs untouched.
export function projectBeats(data) {
  if (!data) return data;
  function index(owner,a,b) {
    if (!owner) return;
    for (const key of b?[a,b]:[a]) {
      if (typeof owner[key]!=='string') continue;
      const fractions=owner._fractions??={};
      fractions[key]=owner[key];
      owner[key]=decimal(owner[key]);
    }
  }
  index(data,'lengthBeats');
  index(data.loop,'start','end');
  for (const pattern of data.patterns??[]) {
    index(pattern,'length');
    for (const note of pattern.notes) index(note,'start','duration');
  }
  for (const note of data.notes??[]) index(note,'start','duration');
  for (const clip of data.clips??[]) index(clip,'start','length');
  for (const track of data.tracks??[]) for (const lane of track.automation??[]) {
    for (const point of lane.points) index(point,'beat');
  }
  return data;
}

// Serialization is limited to project data. Scope hashes and handoffs use the
// original protocol objects, without extra UI fields or float conversion.
export function beatReplacer(key,value) {
  if (key==='_fractions') return undefined;
  if (typeof value==='number' && this._fractions) return beatAt(this,key);
  return value;
}
