import test from 'node:test';
import assert from 'node:assert/strict';
import {blankProject,makeTrack,makePattern,makeClip,detachClip,duplicateClip,adjustVelocity} from '../../web/model.js';
import {exampleProposal,parseProposal,selectedScope,auditionLoop,handoff} from '../../web/collab.js';
import {timeline,clockLabel,changePoint,decimal} from '../../web/conductor.js';
import {selectRange,readExport,color} from '../../web/studio.js';
import {availableAutomation,presetPatch} from '../../web/instruments.js';

const close = (a,b) => assert.ok(Math.abs(a-b)<1e-8,`${a} vs ${b}`);
test('velocity drag changes selected notes together and preserves the original',()=>{
  const project=blankProject(),pattern=makePattern();
  pattern.notes=[{id:'a',velocity:.7},{id:'b',velocity:.92},{id:'c',velocity:.4}];
  project.patterns=[pattern];
  const changed=adjustVelocity(project,pattern.id,['a','b'],.2);
  assert.deepEqual(changed.patterns[0].notes.map(n=>n.velocity),[.9,1,.4]);
  assert.equal(pattern.notes[0].velocity,.7);
  pattern.generator={kind:'euclid'};
  assert.equal(adjustVelocity(project,pattern.id,['c'],.2),project);
});

test('tempo map preserves the ratio inside a warp, then resumes the nominal pace',()=>{
  const p = {tempo:120, conductor:{
    tempos:[{beat:4,bpm:60},{beat:8,bpm:180}],
    anchors:[{beat:0,seconds:0},{beat:8,seconds:9},{beat:11,seconds:11}],
    markers:[{name:'hit',seconds:'15/2'},{name:'pickup',beat:'4/3'}]}};
  const map = timeline(p);
  close(map.beatToSec(4),3);
  close(map.beatToSec(8),9);
  close(map.beatToSec(11),11);
  close(map.beatToSec(14),12);
  close(map.bpmAt(4),40);
  close(map.bpmAt(8),90);
  close(map.bpmAt(11),180);
  close(map.markers[0].seconds,1);
  close(map.markers[1].beat,7);
  assert.equal(map.markers[1].index,0);
  for(let step=0;step<2400;++step) {
    const beat=step/97;
    close(map.secToBeat(map.beatToSec(beat)),beat);
  }
  assert.equal(clockLabel(59.9997),'01:00.000');
  assert.equal(clockLabel(40.2),'00:40.200');
  assert.equal(decimal('3/5'),.6);
});

test('marker editing preserves rational values and rejects duplicate names and nonmonotone anchors',()=>{
  const p = blankProject();
  const a = changePoint(p,'markers',-1,{unit:'seconds',value:'1.2',name:'Cut'});
  assert.equal(a.conductor.markers[0].seconds,1.2);
  assert.throws(()=>changePoint(a,'markers',-1,{unit:'beat',value:'4',name:'Cut'}));
  const b=changePoint(a,'markers',0,{unit:'beat',value:'4/3',name:'Lead'});
  assert.deepEqual(b.conductor.markers,[{name:'Lead',beat:'4/3'}]);
  assert.deepEqual(changePoint(b,'markers',0,null).conductor.markers,[]);
  const c=changePoint(b,'anchors',-1,{beat:4,seconds:'3/2'});
  assert.throws(()=>changePoint(c,'anchors',-1,{beat:8,seconds:'4/3'}));
  assert.throws(()=>changePoint(c,'tempos',-1,{beat:6,bpm:0}));
  assert.equal(p.conductor,undefined);
});

test('scope selects exact resolved occurrences in the chosen clip only, not sibling repeats',()=>{
  const project = blankProject(), trackId=project.tracks[0].id;
  const clip={id:'clip/1',trackId,start:2,length:8};
  const notes=['clip/1/n/2/0','clip/1/n/2/1','clip/1/n/3/0','clip/2/n/2/0']
    .map(id=>({id,clipId:id.slice(0,6)}));
  const scope=selectedScope(project,trackId,clip,null,new Set(['n/2']),{notes});
  assert.deepEqual(scope,{trackId,start:2,end:10,clipId:clip.id,noteIds:['clip/1/n/2/0','clip/1/n/2/1']});
  assert.throws(()=>selectedScope(project,trackId,clip,null,new Set(['missing']),{notes}));
  assert.deepEqual(selectedScope(project,trackId,clip,{start:4,end:8},new Set(['n/2']),{notes}),{trackId,start:4,end:8});
  assert.deepEqual(selectRange(7.97,1.01,.25,12),{start:1,end:8});
  assert.deepEqual(selectRange(-8,6,1,4),{start:0,end:4});
  assert.equal(selectRange(.01,.02,.25,4),null);
});

test('the handoff binds revision and scope and refuses a broader or stale proposal',()=>{
  const context={revision:'v1',scope:{trackId:'lead',start:4,end:8,noteIds:['n/0']}};
  const proposal=exampleProposal(context,'lift');
  const fenced='```json\n'+JSON.stringify(proposal)+'\n```';
  assert.deepEqual(parseProposal(fenced,context),proposal);
  assert.throws(()=>parseProposal(JSON.stringify({...proposal,revision:'old'}),context));
  assert.throws(()=>parseProposal(JSON.stringify({...proposal,scope:{trackId:'lead',start:4,end:8}}),context));
  assert.throws(()=>parseProposal(JSON.stringify({...proposal,operations:[]}),context));
  assert.throws(()=>parseProposal('do things',context));
  assert.match(handoff(context,'Keep the pulse'),/Keep the pulse/);
  assert.doesNotMatch(handoff(context,'Keep the pulse'),/automation \/ parameter/);
  const lane=exampleProposal({revision:'v2',scope:{trackId:'lead',start:4,end:12,parameter:'gain'}});
  assert.equal(lane.operations[0].points[0].beat,8);
});

test('A/B preview uses a bounded temporary loop and does not mutate the authored loop',()=>{
  const project=blankProject();
  const a=auditionLoop(project,{start:1,end:63},2);
  assert.deepEqual(a.loop,{enabled:true,start:0,end:64});
  assert.deepEqual(project.loop,{enabled:false,start:0,end:16});
  assert.equal(a.tracks,project.tracks);
});

test('independence after an occurrence edit preserves the repeat and insertion identities',()=>{
  const p=blankProject(), pattern=makePattern(4);
  pattern.generator={kind:'euclid'};
  const compiled={id:pattern.id,length:4,notes:[{id:'n/key',pitch:60,velocity:.8,start:0,duration:1}]};
  const clip={...makeClip(p.tracks[0].id,pattern),length:8,edits:[
    {omit:'n/key/0'},{override:{id:'n/key/1',start:4,pitch:66,duration:.5,velocity:.7}},
    {insert:{id:'+0',start:6,pitch:69,duration:1,velocity:.7}}]};
  p.patterns=[pattern];p.clips=[clip];
  assert.throws(()=>detachClip(p,clip.id));
  for (const next of [detachClip(p,clip.id,compiled),duplicateClip(p,clip.id,true,compiled).project]) {
    const copied=next.patterns.at(-1), noteId=copied.notes[0].id;
    const edits=next.clips.at(-1).edits;
    assert.equal(copied.generator,null);
    assert.notEqual(noteId,'n/key');
    assert.equal(edits[0].omit,noteId+'/0');
    assert.equal(edits[1].override.id,noteId+'/1');
    assert.equal(edits[2].insert.id,'+0');
  }
  assert.equal(clip.edits[0].omit,'n/key/0');
});

test('articulated voices expose expression, choir exposes vowels, presets leave voice-independent parameters intact',()=>{
  for (const instrument of ['choir','bowed','glass']) {
    const track=makeTrack(0,instrument);
    track.patch.synth={fold:2};
    assert.ok(availableAutomation(track).includes('expression'));
    assert.equal(availableAutomation(track).includes('vowel'),instrument==='choir');
    assert.ok(presetPatch(track,0).tone!==presetPatch(track,1).tone);
    assert.equal(presetPatch(track,0).synth.fold,2);
    assert.deepEqual(track.patch.synth,{fold:2});
  }
  assert.deepEqual(availableAutomation(makeTrack(0,'synth')),['gain','pan','cutoff','wobbleRate','pmIndex','fold','drive','vowel','bend']);
  assert.notEqual(color('red;display:none'),'red;display:none');
});

test('range and folded-loop delivery keep independent context and tail controls',()=>{
  const values={mode:'range',unit:'frames',start:12,end:123,format:'pcm16',stems:true,buses:true,before:5,after:7,tail:12,fade:3};
  const form={querySelectorAll:()=>[],querySelector(selector){
    const v=values[selector.slice(8)];
    return {value:String(v),valueAsNumber:Number(v),checked:!!v};
  }};
  const range=readExport(form);
  assert.deepEqual(range.range,{unit:'frames',start:12,end:123});
  assert.deepEqual(range.targets,[{kind:'master'},{kind:'tracks'},{kind:'buses'}]);
  assert.deepEqual(range.context,{beforeFrames:5,afterFrames:7});
  assert.equal(range.loopTail,undefined);
  values.mode='loop';
  const loop=readExport(form);
  assert.deepEqual(loop.loopTail,{frames:12,fadeFrames:3});
  assert.equal(loop.context,undefined);
  values.end=0;
  assert.throws(()=>readExport(form));
});
