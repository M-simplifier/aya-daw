import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, mkdir, readFile, readdir, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

const repository = fileURLToPath(new URL('../../', import.meta.url));
assert(process.argv[2], 'Usage: node tests/mcp/smoke.mjs PATH_TO_AYA_SCORE');
const executable = resolve(process.argv[2]);
const scratch = process.env.AYA_MCP_CHECKS ?? join(repository, '.work', 'mcp-smoke');
await mkdir(scratch, { recursive: true });
const run = await mkdtemp(join(scratch, 'run-'));
const source = join(run, '試験曲.aya');
const work = join(run, '作業 [mcp]');
const score = join(repository, 'examples', 'synth-patches.score.json');
const cli = (...args) => JSON.parse(execFileSync(executable, args,
  { encoding: 'utf8', windowsHide: true, timeout: 60000 }));
cli('build', score, source);
const original = await readFile(source);
await mkdir(work);
await writeFile(join(work, 'keep.txt'), 'existing workspace');

// Small, dependency-free MCP client. Stdout can contain only JSON-RPC frames.
class Client {
  #child;
  #pending = new Map();
  #closed;
  #next = 1;
  #metadata;
  stray = [];
  stderr = '';

  constructor(source, work, metadata) {
    this.#metadata = metadata;
    this.#child = spawn(executable, ['mcp', source, work], { windowsHide: true });
    this.#child.stdout.setEncoding('utf8');
    this.#child.stderr.setEncoding('utf8');
    this.#child.stderr.on('data', text => { this.stderr += text; });
    createInterface({ input: this.#child.stdout }).on('line', line => {
      try {
        const message = JSON.parse(line);
        assert.equal(message.jsonrpc, '2.0');
        const receive = this.#pending.get(message.id);
        if (receive) receive(message);
        else this.stray.push(message);
      } catch (error) {
        this.stray.push(error);
      }
    });
    this.#closed = once(this.#child, 'close');
  }

  raw(bytes) { this.#child.stdin.write(bytes); }

  wait(id) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.#pending.delete(id);
        reject(new Error(`No MCP response for ${id}. stderr: ${this.stderr}`));
      }, 55000);
      this.#pending.set(id, message => {
        clearTimeout(timer);
        this.#pending.delete(id);
        resolve(message);
      });
    });
  }

  request(method, params = {}, metadata = this.#metadata) {
    const id = this.#next++;
    const receive = this.wait(id);
    this.raw(JSON.stringify({ jsonrpc: '2.0', method, id,
      params: { ...params, ...(metadata ? { _meta: metadata } : {}) } }) + '\r\n');
    return receive;
  }

  notify(method, params) { this.raw(JSON.stringify({ jsonrpc: '2.0', method, params }) + '\n'); }

  async call(name, args = {}) {
    const result = await this.request('tools/call', { name, arguments: args });
    assert(result.result, JSON.stringify(result.error));
    assert.equal(result.result.content[0].type, 'text');
    assert.deepEqual(JSON.parse(result.result.content[0].text), result.result.structuredContent);
    return result.result;
  }

  async tool(name, args) {
    const result = await this.call(name, args);
    assert.equal(result.isError, false, JSON.stringify(result.structuredContent.errors));
    return result.structuredContent;
  }

  async close() {
    this.#child.stdin.end();
    const timeout = setTimeout(() => this.#child.kill(), 5000);
    try {
      const [exitCode, signal] = await this.#closed;
      assert.equal(exitCode, 0, `MCP exit ${exitCode} (${signal}). stderr: ${this.stderr}`);
      assert.equal(this.stderr, '');
      assert.deepEqual(this.stray, []);
    } finally {
      clearTimeout(timeout);
    }
  }
}

const legacy = new Client(source, work);
try {
  const initialization = await legacy.request('initialize', {
    protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 'aya-smoke', version: '1' }
  });
  assert.equal(initialization.result.protocolVersion, '2025-11-25');
  assert.deepEqual(initialization.result.capabilities, { tools: {} });
  assert.equal((await legacy.request('tools/list')).error.code, -32002);
  legacy.notify('notifications/initialized');
  const { tools } = (await legacy.request('tools/list')).result;
  assert.deepEqual(tools.map(tool => tool.name), ['aya_inspect', 'aya_schema', 'aya_query', 'aya_propose',
    'aya_preview', 'aya_apply', 'aya_discard', 'aya_save', 'aya_export', 'aya_perform', 'aya_merge', 'aya_loop']);
  assert(tools.every(tool => tool.inputSchema.type === 'object'));
  assert.equal((await legacy.request('tools/call', { name: 'run_command' })).error.code, -32602);
  assert.equal((await legacy.request('resources/read', { uri: 'file:///secret' })).error.code, -32601);
  await badFrame(legacy, 'not JSON\n', 'Invalid UTF-8 JSON');
  await badFrame(legacy, '['.repeat(49) + ']'.repeat(49) + '\n', 'JSON nesting');
  await badFrame(legacy, 'x'.repeat(512 * 1024 + 1) + '\n', '512 KiB');
  assert.deepEqual((await legacy.request('ping')).result, {});

  const inspection = await legacy.tool('aya_inspect');
  assert.equal(inspection.title, 'Fold and Bronze');
  const bell = inspection.items.find(track => track.name === 'Bronze bell');
  assert(bell, 'Discover the track by its human-readable name');
  const broad = { trackId: bell.id, start: 8, end: 12 };
  const first = await legacy.tool('aya_query', { scope: broad, limit: 1 });
  assert.equal(first.items.length, 1);
  assert.equal(first.nextOffset, 1);
  const next = await legacy.tool('aya_query', { scope: broad, limit: 1, offset: first.nextOffset });
  assert.notEqual(next.items[0].id, first.items[0].id);
  assert.equal(next.total, first.total);
  const scope = { ...broad, noteIds: [first.items[0].id] };
  const before = await legacy.tool('aya_query', { scope });
  assert.equal(before.total, 1);
  const request = { scope, revision: before.revision, operations: [{ op: 'transpose', semitones: 0.25 }] };
  const proposal = await legacy.tool('aya_propose', { request });
  assert.equal(proposal.changeCount, 1);
  const comparison = await legacy.call('aya_preview', { proposalId: proposal.proposalId,
    range: { unit: 'frames', start: before.startFrame, end: before.startFrame + 48000 }, inlineAudio: true });
  assert.equal(comparison.isError, false, JSON.stringify(comparison.structuredContent.errors));
  const { takes, directory } = comparison.structuredContent;
  assert.equal(resolve(directory, '..'), work + '-2');
  const samples = [];
  for (const [index, take] of takes.entries()) {
    const disk = await readFile(take.file);
    const inline = comparison.content[index + 1];
    assert.equal(inline.type, 'audio');
    assert.equal(inline.mimeType, 'audio/wav');
    assert.deepEqual(Buffer.from(inline.data, 'base64'), disk);
    const wave = readWave(disk);
    assert.deepEqual([wave.channels, wave.rate, wave.bits, wave.pcm.length], [2, 48000, 16, 192000]);
    samples.push(wave.pcm);
  }
  assert.deepEqual(takes.map(take => take.take), ['before', 'after']);
  assert.notDeepEqual(samples[0], samples[1]);
  assert.equal((await legacy.tool('aya_query', { scope })).items[0].pitch, before.items[0].pitch);
  const tentative = await legacy.tool('aya_query', { scope, proposalId: proposal.proposalId });
  assert.equal(tentative.items[0].pitch, before.items[0].pitch + 0.25);
  const second = await legacy.tool('aya_propose', { request });
  const dropped = await legacy.tool('aya_propose', { request });
  await legacy.tool('aya_discard', { proposalId: dropped.proposalId });
  assert.equal((await legacy.call('aya_apply', { proposalId: dropped.proposalId })).isError, true);
  const pending = (await legacy.tool('aya_inspect')).proposals;
  const conflict = await legacy.call('aya_merge', { proposalIds: [proposal.proposalId, second.proposalId] });
  assert.equal(conflict.structuredContent.errors[0].code, 'merge-note-conflict');
  assert(conflict.structuredContent.errors[0].message.includes(before.items[0].id));
  const missing = await legacy.call('aya_merge', { proposalIds: [proposal.proposalId, dropped.proposalId] });
  assert.equal(missing.structuredContent.errors[0].code, 'stale-proposal');
  assert.equal((await legacy.call('aya_merge', { proposalIds: [proposal.proposalId, proposal.proposalId] })).isError, true);
  assert.deepEqual((await legacy.tool('aya_inspect')).proposals, pending, 'A rejected merge keeps every pending ID');

  const harmonyScope = { ...broad, noteIds: [next.items[0].id] };
  const harmony = await legacy.tool('aya_query', { scope: harmonyScope });
  const complement = await legacy.tool('aya_propose', { request: { scope: harmonyScope,
    revision: harmony.revision, operations: [{ op: 'transpose', semitones: -1 }] } });
  const inputs = [proposal.proposalId, complement.proposalId];
  const merged = await legacy.tool('aya_merge', { proposalIds: inputs });
  assert.equal(merged.sessionRevision, 0);
  assert.equal(merged.changeCount, 2);
  assert.deepEqual(merged.mergedProposalIds, inputs);
  assert.deepEqual((await legacy.tool('aya_inspect')).proposals, [second.proposalId, merged.proposalId]);
  for (const id of inputs) {
    const consumed = await legacy.call('aya_apply', { proposalId: id });
    assert.equal(consumed.structuredContent.errors[0].code, 'stale-proposal');
  }
  const mergedBefore = await legacy.tool('aya_query', { scope: harmonyScope });
  const mergedAfter = await legacy.tool('aya_query', { scope: harmonyScope, proposalId: merged.proposalId });
  assert.equal(mergedBefore.items[0].pitch, harmony.items[0].pitch);
  assert.equal(mergedAfter.items[0].pitch, harmony.items[0].pitch - 1);
  const range = { unit: 'beats', start: 8, end: 12 };
  const audition = await legacy.tool('aya_preview', { proposalId: merged.proposalId, range });
  assert.notDeepEqual(await readFile(audition.takes[0].file), await readFile(audition.takes[1].file));
  const applied = await legacy.tool('aya_apply', { proposalId: merged.proposalId });
  assert.equal(applied.sessionRevision, 1);
  const committedAudio = await legacy.tool('aya_preview', { range });
  assert.deepEqual(await readFile(committedAudio.takes[0].file), await readFile(audition.takes[1].file));
  const stale = await legacy.call('aya_apply', { proposalId: second.proposalId });
  assert.equal(stale.structuredContent.errors[0].code, 'stale-proposal');
  assert.equal((await legacy.call('aya_save', { path: source })).isError, true);
  assert.equal((await legacy.call('aya_export', { request: { output: source } })).isError, true);

  const saved = await legacy.tool('aya_save');
  const anotherSave = await legacy.tool('aya_save');
  assert.notEqual(saved.file, anotherSave.file);
  assert.deepEqual(await readFile(saved.file), await readFile(anotherSave.file));
  const scopeFile = join(run, 'scope.json');
  await writeFile(scopeFile, JSON.stringify(scope));
  assert.equal(cli('query', saved.file, scopeFile).notes[0].pitch, tentative.items[0].pitch);
  assert.equal(cli('query', source, scopeFile).notes[0].pitch, before.items[0].pitch);

  const exportRequest = { mode: 'range', range: { unit: 'seconds', start: 3.5, end: 4 },
    targets: [{ kind: 'master' }, { kind: 'track', id: bell.id }] };
  const exportResponse = legacy.request('tools/call', { name: 'aya_export', arguments: { request: exportRequest } });
  legacy.raw('{"jsonrpc":"2.0","method":"tools/call","id":"cancel-me","params":{"name":"aya_inspect"}}\n' +
    '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"cancel-me"}}\n');
  const exported = (await exportResponse).result.structuredContent;
  assert.equal(exported.manifest.fileCount, 2);
  const savedManifest = JSON.parse(await readFile(exported.manifestFile, 'utf8'));
  assert.deepEqual(savedManifest.files, exported.manifest.files);
  assert.equal(readWave(await readFile(join(exported.directory, 'master.wav'))).pcm.length, 24000 * 6);

  const loopRequest = {rmsDbfs:-18,range:{unit:'seconds',start:0,end:1},
    states:[{id:'soft',mute:[bell.id]}], path:{unit:'frames',points:
      Array.from({length:20},(_,i)=>[i*2400,{master:100-i-1,soft:i+1}])}};
  const oldFiles = await readdir(work + '-2');
  assert.deepEqual(await legacy.tool('aya_schema',{kind:'loop'}),cli('schema','loop'));
  const planned = await legacy.tool('aya_loop',{request:loopRequest,planOnly:true});
  assert.equal(planned.sessionRevision,1);
  assert.equal(planned.fitsExportLimit,true);
  assert.equal(planned.plan.wavBytes,3*(44+4*48000));
  assert.equal(planned.plan.preview.points.length,16);
  assert.equal(planned.plan.preview.pointCount,21);
  assert.deepEqual(planned.plan.files.map(f=>f.muteCount),[0,1]);
  assert.equal((await legacy.call('aya_loop',{request:loopRequest,output:source})).isError,true);
  assert.equal((await legacy.call('aya_loop',{request:{...loopRequest,states:[]}})).isError,true);
  assert.deepEqual(await readdir(work + '-2'),oldFiles);
  const loop = await legacy.tool('aya_loop',{request:loopRequest});
  assert.equal(loop.manifest.wavBytes,planned.plan.wavBytes);
  assert.deepEqual(loop.manifest.preview,planned.plan.preview);
  const file = join(run,'loop.json'), bundle = join(run,'cli-loop');
  await writeFile(file,JSON.stringify(loopRequest));
  assert.deepEqual(cli('loop',saved.file,file,bundle),JSON.parse(await readFile(loop.manifestFile)));
  for (const wav of ['master.wav','state-soft.wav','preview.wav']) {
    assert.deepEqual(await readFile(join(loop.directory,wav)),await readFile(join(bundle,wav)));
  }

  const performance = await legacy.tool('aya_perform', {
    rules: { version: 1, rules: [{ id: 'echo', on: 'hit', track: bell.id, pattern: 'bell-riff' }], silenceOn: 'stop' },
    events: { version: 1, events: [{ name: 'hit', frame: 4800 }, { name: 'stop', second: 0.4 }] },
    request: { mode: 'range', range: { unit: 'seconds', start: 0, end: 1 } }
  });
  assert.equal(performance.performance.silenceFrame, 19200);
  assert(performance.performance.noteCount > 0);
  const { pcm } = readWave(await readFile(join(performance.directory, 'master.wav')));
  assert(pcm.subarray(0, 19200 * 6).some(byte => byte !== 0));
  assert(pcm.subarray(19200 * 6).every(byte => byte === 0));
  assert.equal((await legacy.tool('aya_inspect')).sessionRevision, 1);
} finally {
  await legacy.close();
}

const meta = {
  'io.modelcontextprotocol/protocolVersion': '2026-07-28',
  'io.modelcontextprotocol/clientCapabilities': {}
};
const modern = new Client(source, work, meta);
try {
  const unsupported = await modern.request('server/discover', {}, { ...meta,
    'io.modelcontextprotocol/protocolVersion': '2099-01-01' });
  assert.equal(unsupported.error.code, -32022);
  assert.deepEqual(unsupported.error.data.supported, ['2026-07-28']);
  const discovery = (await modern.request('server/discover')).result;
  assert.equal(discovery.resultType, 'complete');
  assert.deepEqual(discovery.supportedVersions, ['2026-07-28']);
  assert.equal(discovery._meta['io.modelcontextprotocol/serverInfo'].name, 'aya-score');
  assert.equal((await modern.request('tools/list', {}, false)).error.code, -32602);
  assert.equal((await modern.request('tools/list')).result.resultType, 'complete');
  assert.equal((await modern.call('aya_inspect')).resultType, 'complete');
  assert.equal((await modern.tool('aya_inspect')).sessionRevision, 0);
  const modernSave = await modern.tool('aya_save');
  assert.equal(resolve(modernSave.file, '..', '..'), work + '-3');
} finally {
  await modern.close();
}

assert.deepEqual(await readFile(source), original);
assert.equal(await readFile(join(work, 'keep.txt'), 'utf8'), 'existing workspace');
console.log(`MCP smoke passed. Artifacts: ${run}`);

async function badFrame(client, frame, expected) {
  const response = client.wait(null);
  client.raw(frame);
  const { error } = await response;
  assert.equal(error.code, -32700);
  assert(error.message.includes(expected));
}

function readWave(bytes) {
  assert.equal(bytes.toString('ascii', 0, 4), 'RIFF');
  assert.equal(bytes.readUInt32LE(4) + 8, bytes.length);
  assert.equal(bytes.toString('ascii', 8, 12), 'WAVE');
  const chunks = new Map();
  for (let start = 12; start < bytes.length;) {
    const size = bytes.readUInt32LE(start + 4);
    chunks.set(bytes.toString('ascii', start, start + 4), bytes.subarray(start + 8, start + 8 + size));
    start += 8 + size + (size % 2);
  }
  const format = chunks.get('fmt ');
  assert(format && chunks.has('data'));
  return { channels: format.readUInt16LE(2), rate: format.readUInt32LE(4),
    bits: format.readUInt16LE(14), pcm: chunks.get('data') };
}
