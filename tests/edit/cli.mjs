// node tests/edit/cli.mjs PATH_TO_AYA_SCORE
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {mkdirSync, mkdtempSync, readFileSync, writeFileSync} from 'node:fs';
import {join, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const repo = fileURLToPath(new URL('../../', import.meta.url));
const cli = resolve(process.argv[2] ?? join(repo, '.work/bin/aya-score.exe'));
const parent = process.env.AYA_EDIT_CHECKS ?? join(repo, '.work', 'edit-checks');
mkdirSync(parent, {recursive:true});
const work = mkdtempSync(join(parent, 'take-'));
const example = name => join(repo, 'examples', name + '.json');
const read = name => JSON.parse(readFileSync(resolve(work,name),'utf8'));
function save(name,value) {
  writeFileSync(join(work,name), JSON.stringify(value));
  return name;
}
function run(...args) {
  const result = spawnSync(cli,args,{cwd:work,encoding:'utf8',windowsHide:true,maxBuffer:16*1024*1024});
  if (result.error) throw result.error;
  return result;
}
function ok(...args) {
  const result = run(...args);
  assert.equal(result.status,0,args.join(' ') + '\n' + result.stderr);
  return JSON.parse(result.stdout);
}
function rejected(code,...args) {
  const result = run(...args);
  assert.notEqual(result.status,0,args.join(' '));
  assert.ok(JSON.parse(result.stderr).errors.some(e=>e.code===code),result.stderr);
}

const song = 'original.aya', revised = 'answer.aya';
ok('build',example('edit-repeat.score'),song);
const original = read(song);
const sample = read(example('edit-repeat'));
const context = ok('query',song,save('scope.json',sample.scope));
assert.deepEqual(context.notes.map(n=>[n.id,n.start,n.duration,n.pitch]),
  [['score.clip.1/tower.g3/2',11,0.75,67]]);
assert.equal(context.clips[0].sharedClipCount,2);
assert.equal(context.clips[0].repeatCount,3);
const stamped = {...sample,revision:context.revision};
const proposal = ok('propose',song,save('draft.json',stamped));
assert.equal(proposal.changes.length,1);
const [{kind,before,after}] = proposal.changes;
assert.equal(kind,'update');
assert.equal(before.id,after.id);
assert.deepEqual([after.start,after.duration,after.pitch,after.velocity],[11.125,0.5,67.25,0.65]);
const report = save('proposal.json',proposal);
const listen = save('listen.json',{mode:'range',range:{unit:'beats',start:6,end:14}});
ok('export',song,listen,'take-a');
ok('preview',song,report,listen,'take-b');
assert.deepEqual(read(song),original);
ok('apply',song,report,revised);
ok('export',revised,listen,'accepted');
const a = readFileSync(join(work,'take-a/master.wav'));
const b = readFileSync(join(work,'take-b/master.wav'));
assert.ok(b.equals(readFileSync(join(work,'accepted/master.wav'))),'Reopened project must reproduce the audition');
assert.equal(a.length,b.length);
assert.ok(!a.equals(b),'The changed note must reach the rendered mix');
const data = a.indexOf('data');
assert.ok(data >= 36 && data < 128);
const frame = beat => Math.round(48000*60*beat/112);
const prior = data+8+(frame(11)-frame(6))*6; // two PCM24 channels
assert.ok(a.subarray(0,prior).equals(b.subarray(0,prior)),'PCM before the selected attack changed');
assert.ok(!a.subarray(prior,prior+4800*6).equals(b.subarray(prior,prior+4800*6)));
const changed = read(revised);
assert.deepEqual(changed.project.patterns,original.project.patterns);
assert.deepEqual(changed.project.clips[1],original.project.clips[1]);
assert.deepEqual(ok('query',revised,'scope.json').editedNoteIds,[after.id]);
save('protected.aya',{preserve:true});
rejected('revision-conflict','apply',revised,report,'protected.aya');
rejected('missing-revision','apply',song,example('edit-repeat'),'protected.aya');
rejected('report-conflict','apply',song,save('stale.json',{...proposal,changes:[]}),'protected.aya');
assert.deepEqual(read('protected.aya'),{preserve:true});
const undo = ok('propose',revised,save('undo.json',{scope:sample.scope,operations:[{op:'restore'}]}));
ok('apply',revised,save('approved.json',undo),'restored.aya');
assert.deepEqual(read('restored.aya'),original);

ok('build',example('synth-patches.score'),'fold.aya');
assert.equal(ok('query','fold.aya',example('edit-scope')).notes.length,1);
assert.equal(ok('propose','fold.aya',example('edit-request')).changes.length,1);
const phrase = ok('propose','fold.aya',example('edit-phrase'));
assert.deepEqual(phrase.changes.map(c=>c.kind).sort(),['automation','delete','insert','update']);
ok('apply','fold.aya',save('phrase.json',phrase.request),'fold-revised.aya');
assert.equal(read('fold-revised.aya').project.tracks[1].automation.find(l=>l.parameter==='pan').points.length,4);

const answer = {trackId:'answer',start:12,end:16};
const answerBefore = ok('query',song,save('answer-scope.json',answer));
const reply = ok('propose',song,save('answer-draft.json',{
  scope:answer, revision:answerBefore.revision,
  operations:[{op:'transpose',id:answerBefore.notes[0].id,semitones:-2}]
}));
const merged = ok('merge',song,save('merge.json',{proposals:[proposal,reply.request]}));
assert.deepEqual(ok('merge',song,save('reverse.json',{proposals:[reply,proposal.request]})),merged);
assert.deepEqual(merged.changes.map(c=>c.after.id).sort(),[after.id,answerBefore.notes[0].id].sort());
const mergedFile = save('merged-proposal.json',merged);
ok('preview',song,mergedFile,listen,'take-merged');
ok('apply',song,mergedFile,'duet.aya');
ok('export','duet.aya',listen,'merged-accepted');
const duet = readFileSync(join(work,'take-merged/master.wav'));
assert.ok(duet.equals(readFileSync(join(work,'merged-accepted/master.wav'))));
assert.ok(!duet.equals(b), 'The other track changes the merged mix');
assert.ok(duet.subarray(0,prior).equals(a.subarray(0,prior)), 'The earlier attacks are unchanged');
assert.deepEqual(read(song),original);
rejected('merge-note-conflict','merge',song,save('overlap.json',{proposals:[proposal,proposal.request]}));
rejected('revision-conflict','merge','duet.aya','merge.json');
console.log('PASS linked repeats, PCM audition, acceptance, conflict, undo, mixed phrase and proposal merge',work);
