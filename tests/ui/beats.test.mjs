import test from 'node:test';
import assert from 'node:assert/strict';
import {beatAt,beatReplacer,projectBeats,parseProjectFile,addBeat,subBeat,endBeat,gridBeat,readBeat,withBeats,decimal} from '../../web/beats.js';
import {blankProject,clone,History,duplicateClip,moveClip,moveNotes,resizeNote,editTrack,putAutomation,detachClip,makeTrack} from '../../web/model.js';
import {selectedScope,exampleProposal,auditionLoop} from '../../web/collab.js';
import {selectRange} from '../../web/studio.js';
import {placeStudy,studyFor,melodySources,curveProposal,borrowedRoot} from '../../web/gestures.js';
import {presetPatch,availableAutomation,formantPoint} from '../../web/instruments.js';

const wire=value=>JSON.parse(JSON.stringify(value,beatReplacer));
function fixture() {
  const project=blankProject(), track=project.tracks[0];
  track.name='9/7';
  track.automation=[{parameter:'pan',points:[{beat:'3/7',value:.1}]}];
  return {...project,lengthBeats:'191/3',loop:{enabled:true,start:'1/7',end:'5/3'},
    patterns:[{id:'p',length:'11/7',notes:[{id:'n',start:'1/7',duration:'3/7',pitch:62,velocity:.8}],transforms:[]}],
    clips:[{id:'c',trackId:track.id,patternId:'p',start:'2/7',length:'11/7',gain:1,transpose:0,
      edits:[{override:{id:'n/0',start:'2/7',duration:'3/7',pitch:62,velocity:.7}}]}],
    conductor:{markers:[{name:'3/4',beat:'7/9'}]}};
}

test('literal beats round trip with copies, undo and unrelated edits, including automation and occurrence exceptions',()=>{
  const original=fixture(), p=projectBeats(clone(original)), history=new History(p);
  assert.equal(p.clips[0].length,11/7);
  assert.equal(p.tracks[0].name,'9/7');
  assert.deepEqual(wire(p),original);
  const id=p.tracks[0].id;
  history.commit(editTrack(p,id,{mute:true}));
  history.commit(detachClip(history.present,'c'));
  const detached=wire(history.present);
  assert.equal(detached.patterns.at(-1).notes[0].start,'1/7');
  assert.equal(detached.clips[0].edits[0].override.duration,'3/7');
  history.undo();
  assert.deepEqual(wire(history.present),{...original,tracks:[{...original.tracks[0],mute:true}]});
  history.undo();
  assert.deepEqual(wire(history.present),original);
  const copy=wire(duplicateClip(p,'c',true).project);
  assert.equal(copy.clips[1].start,'13/7');
  assert.equal(copy.clips[1].length,'11/7');
  assert.equal(copy.patterns[1].notes[0].duration,'3/7');
  const target=makeTrack(1,'choir');
  const next=moveClip({...p,tracks:[...p.tracks,target]},'c',beatAt(p.clips[0],'start'),target.id,0);
  assert.equal(wire(next).clips[0].start,'2/7');
  assert.equal(next.clips[0].trackId,target.id);
});

test('tuplets use exact grid units and land on the boundary after repeated moves',()=>{
  assert.equal(gridBeat(.33,1/3),'1/3');
  assert.equal(gridBeat(.73,1/7),'5/7');
  assert.equal(readBeat('1/5'),.2);
  assert.equal(addBeat(.1,.2),.3);
  assert.equal(subBeat('8/7','1/7'),1);
  assert.equal(readBeat('2/6'),'1/3');
  assert.equal(readBeat('0.33333333333333333333'),'33333333333333333333/100000000000000000000');
  const big=`1${'0'.repeat(500)}1/3${'0'.repeat(500)}1`;
  assert.equal(decimal(big),1/3);
  assert.equal(readBeat(big),big);
  for(const bad of ['0/0','1/0','', 'aaa', '0/0x1'])assert.throws(()=>readBeat(bad));
  let p=projectBeats(fixture());
  for(let i=1;i<=7;i++)p=moveNotes(p,'p',['n'],1/7,0,1/7);
  let note=p.patterns[0].notes[0];
  assert.equal(beatAt(note,'start'),'8/7');
  assert.equal(endBeat(note,'duration'),'11/7');
  p=resizeNote(p,'p','n',4,1/7);
  assert.equal(wire(p).patterns[0].notes[0].duration,'3/7');
  const points=p.tracks[0].automation[0].points;
  const p2=putAutomation(p,p.tracks[0].id,'pan',[...points,withBeats({value:.2},{beat:'1/7'})]);
  assert.deepEqual(wire(p2).tracks[0].automation[0].points.map(i=>i.beat),['1/7','3/7']);
});

test('collaborative editing keeps exact endpoints and uses a rational midpoint',()=>{
  const p=projectBeats(fixture()), id=p.tracks[0].id;
  const scope=selectedScope(p,id,p.clips[0]);
  assert.deepEqual(scope,{trackId:id,start:'2/7',end:'13/7',clipId:'c'});
  const range=selectRange(.12,.86,1/7,20);
  const direct=selectedScope(p,id,null,range);
  assert.equal(direct.start,'1/7');assert.equal(direct.end,'6/7');
  const req=exampleProposal({scope:{...scope,parameter:'pan'},revision:'v'});
  assert.equal(req.operations[0].points[0].beat,'15/14');
  assert.equal(wire(auditionLoop(p,scope,1)).loop.end,'20/7');
});

test('piano and fracture sessions keep the existing performance and enter the history in one step',()=>{
  for(const instrument of ['piano','fracture']) {
    const source=makeTrack(0,instrument);
    source.patch=presetPatch(source,0);
    const p={...blankProject(),tracks:[source]};
    const study=studyFor(instrument,7,5,instrument==='piano'?50:31,.75);
    const first=placeStudy(p,source,study,4,true);
    assert.equal(first.project.tracks.length,1);
    assert.deepEqual(first.project.loop,{enabled:true,start:4,end:12});
    const shaped=first.project.tracks[0];
    assert.equal(shaped.automation[0].parameter,instrument==='piano'?'pedal':'wobbleRate');
    assert.equal(shaped.automation[0].points[0].beat,4);
    assert.ok(study.notes.some(n=>beatAt(n,'start')==='4/7'));
    assert.ok(study.notes.every(n=>n.start+n.duration<=8));
    const saved=wire(first.project);
    const other=placeStudy(first.project,shaped,studyFor(instrument,3,4,40,.5,true),16,false);
    assert.deepEqual(wire(first.project),saved);
    assert.equal(other.project.tracks.length,2);
    assert.equal(other.project.clips[0],first.clip);
    assert.deepEqual(other.track.patch,source.patch);
    const history=new History(first.project);
    history.commit(other.project);
    history.undo();assert.deepEqual(wire(history.present),saved);
  }
});

test('instrument controls expose only supported lanes and permit moving a vowel in both directions',()=>{
  assert.deepEqual(availableAutomation(makeTrack(0,'piano')),['gain','pan','cutoff','pedal','bend']);
  assert.deepEqual(availableAutomation(makeTrack(0,'fracture')),availableAutomation(makeTrack(0,'synth')));
  for(const name of ['kick','snare','hat','sample'])assert.ok(!availableAutomation(makeTrack(0,name)).includes('bend'));
  const settings=presetPatch(makeTrack(0,'fracture'),0).synth;
  const next=formantPoint(settings,48,85);
  assert.equal(next.vowelDepth,-.06);
  assert.equal(next.motionSkew,.1);
  assert.equal(settings.vowelDepth,.82);
});

test('new files are read without rounding any fraction token',()=>{
  const p=fixture();
  assert.deepEqual(parseProjectFile(JSON.stringify(p)),p);
  const supportsSource=JSON.parse('1',(_k,_v,context)=>context?.source);
  if(supportsSource) {
    const source='{"start":0.33333333333333333333,"name":"0.3","duration":1e-7}';
    assert.deepEqual(parseProjectFile(source),{start:'33333333333333333333/100000000000000000000',name:'0.3',duration:1e-7});
  }
});

test('curve recipes use only the target parameter and place exact interior beats',()=>{
  const scope={trackId:'c',parameter:'bend',start:'1/7',end:'9/7'};
  const proposal=curveProposal({scope,revision:'r'},0);
  assert.equal(proposal.scope,scope);
  assert.equal(proposal.revision,'r');
  assert.equal(proposal.operations[0].parameter,'bend');
  const points=proposal.operations[0].points;
  assert.equal(points[0].beat,'5/28');
  assert.equal(points.at(-1).beat,1.25);
  assert.ok(points.every(p=>decimal(p.beat)>1/7&&decimal(p.beat)<9/7));
});

test('two hands follow the same borrowed top line independently, retaining microtones',()=>{
  const p=projectBeats(fixture());
  const resolved=projectBeats({notes:[{clipId:'c',pitch:42,start:'2/7'},{clipId:'c',pitch:69,start:'1/7'},
    {clipId:'c',pitch:50,start:'1/7'},{clipId:'c',pitch:62.25,start:'2/7'},{clipId:'d',pitch:63,start:2}]});
  const [{steps,first}]=melodySources(p,resolved);
  assert.equal(borrowedRoot(first,'piano'),57);
  assert.equal(borrowedRoot(66,'piano'),54);
  assert.equal(borrowedRoot(66.25,'fracture'),30.25);
  assert.deepEqual(steps,[0,5.25]);
  const {notes}=studyFor('piano',3,5,50,.5,false,steps);
  assert.deepEqual(notes.slice(0,4).map(n=>n.pitch),[50,62,67.25,55.25]);
  assert.equal(beatAt(notes[3],'start'),'4/3');
});
