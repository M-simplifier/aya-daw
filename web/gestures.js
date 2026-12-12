import {makePattern,makeTrack,makeClip,clone,uid,pitchLabel,clamp} from './model.js';
import {readBeat,withBeats,addBeat,subBeat,scaleBeat,beatAt,compareBeat} from './beats.js';

// Both hands use the same four-beat clock. The second chord changes the
// contour independently: a second division of the bar is a musical choice,
// not a randomization of the pitches. Positions are authored as ratios.
const ratio=(n,d)=>readBeat(`${n}/${d}`);
const pitches=[
  [[0,7,15,10,14,7,12],[26,27,22,19,24,22,15]],
  [[-5,2,10,5,9,2,7],[27,26,19,22,24,19,14]],
];
const choices=[3,4,5,7];

// Read the upper voice from the actual placement, including edits and repeats.
// Keep fractional pitch intervals. Fold only octaves to fit the new register.
export function melodySources(project,resolved) {
  const tracks=new Map(project.tracks.map(t=>[t.id,t.name]));
  const patterns=new Map(project.patterns.map(p=>[p.id,p.name]));
  const notes=new Map();
  for(const n of resolved.notes) {
    if(!notes.has(n.clipId))notes.set(n.clipId,new Map());
    const attacks=notes.get(n.clipId), beat=beatAt(n,'start');
    if(!attacks.has(beat)||attacks.get(beat)<n.pitch)attacks.set(beat,n.pitch);
  }
  return project.clips.flatMap(clip=>{
    const attacks=notes.get(clip.id);
    if(!attacks?.size)return [];
    const voice=[...attacks].sort(([a],[b])=>compareBeat(a,b)).slice(0,14).map(([,pitch])=>pitch);
    const steps=voice.map(p=>((p-voice[0])%12+12)%12);
    return [{label:`${tracks.get(clip.trackId)} · ${patterns.get(clip.patternId)}　${beatAt(clip,'start')}拍`,first:voice[0],steps}];
  });
}

export function borrowedRoot(first,instrument) {
  const low=instrument==='piano'?48:29;
  return first-12*Math.floor((first-low)/12);
}

export function studyFor(instrument,low,high,root,depth,contrast=false,steps=[]) {
  const piano=instrument==='piano', notes=[], points=[], leftHand=new Set();
  const push=(pitch,start,duration,velocity,low=false)=>{
    const id=uid('note');
    if(low)leftHand.add(id);
    notes.push(withBeats({id,pitch,velocity},{start,duration}));
  };
  const point=(beat,value)=>points.push({beat,value});
  const dynamics=[.26,.60,.92];
  if (piano && contrast) {
    for(const [i,velocity] of dynamics.entries()) {
      for(const key of [0,7,15,22,26])push(root+key,i*2,.42,velocity,key<=7);
    }
    point(0,0);point(3.9,0);point(4,depth);point(7.6,depth);point(7.7,0);
  } else if (piano) {
    for(const [bar,hands] of pitches.entries()) {
      for(const [hand,count] of [low,high].entries()) {
        for(let i=0;i<count;i++) {
          const offset=bar*4*count+4*i;
          const velocity=(hand?.74:.52)+(i===0?.11:0)-.07*(i%3);
          const interval=steps.length?12*hand+steps[(bar*count+i)%steps.length]:hands[hand][i];
          push(root+interval,ratio(offset,count),ratio(hand?3:2,count),velocity,hand===0);
        }
      }
      const start=4*bar;
      point(start,0);point(start+.12,depth);point(start+3.66,depth);point(start+3.91,0);
    }
  } else {
    // Leave holes for the release tail. The bass voice stays monophonic.
    for(const [bar,count] of [low,high].entries()) {
      const motif=bar?[0,7,3,10,5,7,3]:[0,0,12,7,0,3,5];
      const rate=contrast?4-count/3:count/2, start=bar*4;
      for(let i=0;i<count;i++) {
        const interval=steps.length?steps[(bar*low+i)%steps.length]:motif[i];
        push(root+interval,ratio(bar*4*count+i*4,count),ratio(i===0?15:11,4*count),i===0?.95:.8-.1*(i%2));
      }
      point(start,rate);point(start+1.45,rate);
      point(start+2.65,contrast?3.8:.55);point(start+3.75,contrast?.55:4);
    }
  }
  notes.sort((a,b)=>a.start-b.start||a.pitch-b.pitch);
  const name=piano ? contrast?'同じ和音を三度':`左手 ${low} × 右手 ${high}` : `唸り ${low} → ${high}`;
  return {name,notes,leftHand,lane:{parameter:piano?'pedal':'wobbleRate',points}};
}

export function needsNewTrack(project,track) {
  return !!track.automation.length || project.clips.some(c=>c.trackId===track.id);
}

export function placeStudy(project,source,study,start,loop) {
  if (!Number.isInteger(start)||start<0||start+8>project.lengthBeats) throw new Error('曲の中に8拍入る開始拍を指定してください');
  const fresh=needsNewTrack(project,source);
  if (fresh && project.tracks.length>=64) throw new Error('空のトラックを選ぶか、トラック数を減らしてください');
  const track=fresh ? {...makeTrack(project.tracks.length,source.instrument),name:study.name,
    patch:clone(source.patch),gain:source.gain,pan:source.pan,solo:source.solo} : {...source};
  track.automation=[{parameter:study.lane.parameter,points:study.lane.points.map(({beat,value})=>({beat:start+beat,value}))}];
  const pattern={...makePattern(8),name:study.name,notes:study.notes};
  const clip=makeClip(track.id,pattern,start);
  const tracks=fresh?[...project.tracks,track]:project.tracks.map(t=>t.id===track.id?track:t);
  return {track,clip,project:{...project,tracks,patterns:[...project.patterns,pattern],clips:[...project.clips,clip],
    loop:loop?{enabled:true,start,end:start+8}:project.loop}};
}

export function studyChart({notes,leftHand,lane}) {
  const min=Math.min(...notes.map(n=>n.pitch)),max=Math.max(...notes.map(n=>n.pitch));
  const x=t=>24+t*57, y=p=>16+(max-p)*79/Math.max(1,max-min);
  const pedal=lane.parameter==='pedal', level=v=>146-22*(pedal?v:(v-.5)/3.5);
  const points=lane.points.map(({beat,value})=>`${x(beat)},${level(value)}`).join(' ');
  return `<svg viewBox="0 0 504 166" role="img" aria-label="8拍の音符と${pedal?'ペダルの深さ':'うねりの速さ'}">
    ${Array.from({length:9},(_,i)=>`<path d="M${x(i)} 9V153" stroke="${i%4?'var(--line)':'var(--muted)'}"/>`).join('')}
    <g fill="var(--teal)">${notes.map(n=>`<rect x="${x(n.start)}" y="${y(n.pitch)}" width="${Math.max(2,n.duration*57-1)}" height="5" rx="2" opacity="${n.velocity}" fill="${leftHand.has(n.id)?'var(--accent)':'var(--teal)'}"/>`).join('')}</g>
    <text x="29" y="117">${pedal?'PEDAL':'RATE'}</text>
    <polyline points="${points}" stroke="var(--accent)" stroke-width="1.5" fill="none"/>
    ${lane.points.map(p=>`<circle cx="${x(p.beat)}" cy="${level(p.value)}" r="2" fill="var(--accent)"/>`).join('')}
  </svg>`;
}

export function openStudy(container,project,track,position,engineAvailable,sources,onPlace) {
  const piano=track.instrument==='piano';
  const parts=(name,label,count)=>`<label>${label}<select name="${name}">${choices.map(n=>`<option value="${n}" ${n===count?'selected':''}>${n}音</option>`).join('')}</select></label>`;
  const root=piano?50:31, last=Math.floor(project.lengthBeats-8);
  const start=clamp(Math.round(position),0,Math.max(last,0));
  container.innerHTML=`<form class="study ${piano?'piano-study':''}">
    <p class="dialog-eyebrow">${piano?'PIANO · 8 BEATS':'FRACTURE · 8 BEATS'}</p>
    <h2>${piano?'両手で別々のリズムを弾く':'一息の長さを変えて唸らせる'}</h2>
    <p class="study-tip"></p>
    <div class="study-score"></div>
    <div class="study-form">
      <label>${piano?'奏法':'うねり'}<select name="mode"><option value="0">${piano?'両手':'加速'}</option><option value="1">${piano?'打鍵を比較':'急停止'}</option></select></label>
      ${parts('low',piano?'左手':'前半',3)}${parts('high',piano?'右手':'後半',5)}
      <label>基準音<select name="root">${Array.from({length:13},(_,i)=>`<option value="${root-2+i}" ${i===2?'selected':''}>${pitchLabel(root-2+i)}</option>`).join('')}</select></label>
    </div>
    ${sources.length?`<label class="borrow">旋律を借りる<select name="source"><option value="">譜例のまま</option></select></label>`:''}
    ${piano?`<label class="study-pedal">ペダルの深さ<input type="range" name="depth" value=".84" step=".01" min="0" max="1"><output></output></label>`:''}
    <div class="study-place">
      <label>開始拍<input type="number" name="position" value="${start}" min="0" max="${Math.max(0,last)}" step="1" required></label>
      <label><input type="checkbox" name="loop">この8拍をループにする</label>
    </div>
    <p>${last<0?'8拍分の長さが必要です。曲を長くしてからお試しください。':needsNewTrack(project,track)?'同じ音色の新しいトラックに置きます。':'選んだ空のトラックに置きます。'} 音符と${piano?'ペダル':'うねり'}はあとから編集できます。</p>
    <div class="dialog-actions"><button type="button" data-action="close-modal">戻る</button>
      <button type="submit" value="place" class="${engineAvailable?'':'accent'}" ${last<0?'disabled':''}>譜例を置く</button>
      ${engineAvailable?`<button type="submit" value="play" class="accent" ${last<0?'disabled':''}>置いて再生</button>`:''}</div>
  </form>`;
  const form=container.querySelector('form'), controls=form.elements;
  sources.forEach((item,i)=>controls.source.add(new Option(item.label,String(i))));
  let study;
  function update(event) {
    const compare=controls.mode.value==='1', depth=Number(controls.depth?.value??0);
    controls.low.disabled=controls.high.disabled=piano&&compare;
    if(controls.source)controls.source.disabled=piano&&compare;
    const source=sources[controls.source?.value];
    if(controls.source&&event?.target===controls.source) {
      // Keep the song's tonality when bringing its tune into another part.
      // A fractional root needs one extra option until the next import.
      const next=source?borrowedRoot(source.first,track.instrument):root;
      if(controls.root.length>13)controls.root.remove(13);
      if(!Number.isInteger(next))controls.root.add(new Option(pitchLabel(next),String(next)));
      controls.root.value=String(next);
    }
    if(piano) form.querySelector('output').textContent=`${Math.round(depth*100)}%`;
    form.querySelector('.study-tip').textContent=piano&&compare?'同じ和音を弱く、中くらいに、強く。3回目だけペダルを踏んで余韻を残します。'
      : source?`同時に鳴る音のうち最高音を順に取り、1オクターブに収めます。${piano?'両手で違う速さでたどります。':'前後で刻み方を変えます。'}`
      : piano?'低い音と高い音が4拍ごとに出会います。左右を同じ音数にすると、和音に変わります。'
      : '前半と後半で低音を刻み分けます。短い音の隙間から、うねりの速さの変化を聴いてみてください。';
    study=studyFor(track.instrument,Number(controls.low.value),Number(controls.high.value),Number(controls.root.value),depth,compare,source?.steps);
    form.querySelector('.study-score').innerHTML=studyChart(study);
  }
  form.addEventListener('input',update);
  form.addEventListener('submit',event=>{
    event.preventDefault();
    onPlace(study,controls.position.valueAsNumber,controls.loop.checked,event.submitter?.value==='play');
  });
  update();
}

// Positions are in 32nds of the chosen interval. The native editor supplies
// the original value at each boundary from the real frame-domain curve.
export const curves={
  pedal:[
    ['踏み込む',[[1,1],[29,1],[31,0]]],
    ['半ペダル',[[1,.5],[29,.5],[31,0]]],
    ['踏み替え',[[1,.95],[14,.95],[16,0],[17,.95],[30,.95],[31,0]]],
  ],
  bend:[
    ['しゃくり',[[1,-1.6],[3,-.5],[5,.14],[7,0],[31,0]]],
    ['語尾を下げる',[[1,0],[25,0],[28,-.22],[31,-2]]],
    ['揺らす',[[1,0],[5,0],[8,.14],[11,-.16],[14,.18],[17,-.16],[20,.16],[23,-.14],[26,.12],[29,-.08],[31,0]]],
  ],
  expression:[
    ['ふくらませる',[[1,.3],[12,.65],[20,.93],[25,.75],[31,.2]]],
    ['強く入る',[[1,.95],[6,.62],[18,.57],[29,.68],[31,.26]]],
  ],
  wobbleRate:[
    ['加速',[[1,.5],[10,1],[20,2],[26,4],[31,4]]],
    ['急停止',[[1,2],[10,4],[16,4],[17,.5],[31,.5]]],
  ],
  vowel:[
    ['ウ → ア',[[1,.01],[9,.04],[17,.49],[31,.52]]],
    ['ア → イ',[[1,.5],[15,.48],[20,.77],[26,.97],[31,.98]]],
  ],
};

export function curveProposal({scope,revision},index) {
  const {start,end,parameter}=scope, span=subBeat(end,start);
  const [,shape]=curves[parameter][index];
  const points=shape.map(([part,value])=>({beat:addBeat(start,scaleBeat(span,part,32)),value}));
  return {scope,revision,operations:[{op:'automation',parameter,points}]};
}
