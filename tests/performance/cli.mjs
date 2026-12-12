/** Rebuild both Copper Stairs takes and inspect the actual stereo PCM. */
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {mkdirSync, mkdtempSync, readFileSync} from "node:fs";
import {join, resolve} from "node:path";
import {fileURLToPath} from "node:url";

const root = fileURLToPath(new URL("../../", import.meta.url));
const binary = resolve(process.argv[2] || join(root, ".work", "bin", "aya-score.exe"));
const example = name => join(root, "examples", "perform" + name + ".json");
const run = (...args) => JSON.parse(execFileSync(binary, args, {windowsHide:true, encoding:"utf8"}));

export function checkTake(side, report, wav) {
  const east = side === "east";
  assert.equal(report.sampleRate, 48000);
  assert.equal(report.silenceFrame, 1929600);
  assert.deepEqual(report.events.filter(e => e.name === "fall").map(e => e.frame), [57600,729600]);
  const melody = report.notes.filter(n => n.rule === "song").slice(0,8);
  assert.deepEqual(melody.map(n => n.pitch), east ? [69,69,72,74,69,67,65,62] : [65,69,74,76,74,72,67,69]);
  assert.deepEqual(melody.map(n => n.frame), east
    ? [777600,793600,809600,857600,889600,921600,937600,953600]
    : [777600,801600,825600,841600,873600,897600,921600,945600]);

  assert.equal(wav.toString("ascii",0,4), "RIFF");
  assert.equal(wav.toString("ascii",8,12), "WAVE");
  assert.equal(wav.readUInt16LE(20), 1);
  assert.equal(wav.readUInt16LE(22), 2);
  assert.equal(wav.readUInt32LE(24), 48000);
  assert.equal(wav.readUInt16LE(34), 24);
  assert.equal(wav.toString("ascii",36,40), "data");
  const pcm = wav.subarray(44);
  assert.equal(pcm.length, 2025600*6);
  const cut = 1929600*6;
  assert(pcm.subarray(cut-6,cut).some(byte => byte !== 0));
  assert(pcm.subarray(cut).every(byte => byte === 0), "the tail must be exactly silent");
  const balance = frame => {
    let left = 0, right = 0;
    for (let i = frame*6; i < (frame + 13000)*6; i += 6) {
      left += pcm.readIntLE(i,3)**2;
      right += pcm.readIntLE(i+3,3)**2;
    }
    return 10 * Math.log10(left / right);
  };
  const falls = [57600,729600].map(balance);
  assert(east ? falls[0] > 8 && falls[1] < -8 : falls[0] < -8 && falls[1] > 8);
  console.log({side, leftMinusRightDB:falls, silentFrames:(pcm.length-cut)/6});
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const scratch = join(root, ".work", "performance-tests");
  mkdirSync(scratch, {recursive:true});
  const dir = mkdtempSync(join(scratch,"takes-"));
  const base = join(dir,"base.aya");
  run("build", example(".score"), base);
  const original = readFileSync(base);
  for (const side of ["east","west"]) {
    const project = join(dir,side+".aya");
    const wav = join(dir,side+".wav");
    const {report} = run("perform", base, example(".rules"), example("-"+side+".events"), project);
    assert.deepEqual(readFileSync(base), original);
    run("inspect", project);
    assert.equal(run("render", project, wav).clippedSamples, 0);
    checkTake(side, report, readFileSync(wav));
  }
}
