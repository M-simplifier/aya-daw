import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, readdirSync, realpathSync, writeFileSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

assert.equal(process.platform, "win32");
assert.equal(process.arch, "x64");
const [, , exePath, clangPath, tempPath] = process.argv;
assert(exePath && clangPath, "Usage: node tests/clap/run.mjs AYA_SCORE_EXE GHC_MINGW_CLANG_EXE [EXISTING_SCRATCH_DIRECTORY]");
const exe = resolve(exePath);
const clang = resolve(clangPath);
const thisDirectory = dirname(fileURLToPath(import.meta.url));
const root = resolve(thisDirectory, "../..");
const scratchRoot = realpathSync(tempPath ?? tmpdir());
const work = mkdtempSync(join(scratchRoot, "aya-clap-test-"));
const fixture = join(work, "Aya 効果 fixture.clap");
const common = { cwd: work, encoding: "utf8", windowsHide: true, timeout: 30000 };

function score(...args) {
  const result = spawnSync(exe, args, common);
  assert.ifError(result.error);
  return result;
}

function success(...args) {
  const result = score("clap", ...args);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stderr, "");
  return JSON.parse(result.stdout);
}

function failure(code, ...args) {
  const result = score("clap", ...args);
  assert.notEqual(result.status, 0, result.stdout);
  assert.equal(result.stdout, "");
  const report = JSON.parse(result.stderr);
  assert(report.errors.some(error => error.code === code), JSON.stringify(report));
}

function inputWave(path, rate, channels, frames, samples) {
  const bytes = Buffer.alloc(44 + frames * channels * 2);
  bytes.write("RIFF", 0);
  bytes.writeUInt32LE(bytes.length - 8, 4);
  bytes.write("WAVEfmt ", 8);
  bytes.writeUInt32LE(16, 16);
  bytes.writeUInt16LE(1, 20);
  bytes.writeUInt16LE(channels, 22);
  bytes.writeUInt32LE(rate, 24);
  bytes.writeUInt32LE(rate * channels * 2, 28);
  bytes.writeUInt16LE(channels * 2, 32);
  bytes.writeUInt16LE(16, 34);
  bytes.write("data", 36);
  bytes.writeUInt32LE(bytes.length - 44, 40);
  for (const [frame, channel, sample] of samples) {
    bytes.writeInt16LE(sample * 32768, 44 + (frame * channels + channel) * 2);
  }
  writeFileSync(path, bytes);
}

function wave(path) {
  const bytes = readFileSync(path);
  assert.equal(bytes.toString("ascii", 0, 4), "RIFF");
  assert.equal(bytes.readUInt32LE(4), bytes.length - 8);
  assert.equal(bytes.toString("ascii", 8, 12), "WAVE");
  const chunks = new Map();
  for (let offset = 12; offset < bytes.length;) {
    const size = bytes.readUInt32LE(offset + 4);
    chunks.set(bytes.toString("ascii", offset, offset + 4), bytes.subarray(offset + 8, offset + 8 + size));
    offset += 8 + size + (size % 2);
  }
  const header = chunks.get("fmt ");
  const data = chunks.get("data");
  const format = header.readUInt16LE(0);
  const align = header.readUInt16LE(12);
  const frames = data.length / align;
  assert.equal(header.readUInt16LE(2), 2);
  return {
    format, frames,
    rate: header.readUInt32LE(4),
    fact: chunks.get("fact")?.readUInt32LE(0),
    sample(frame, channel) {
      return format === 3
        ? data.readFloatLE(frame * align + channel * 4)
        : data.readIntLE(frame * align + channel * 3, 3) / 8388608;
    }
  };
}

const id = suffix => `org.aya.fixture.${suffix}`;
const effect = id("effect");

function runInParallel(...args) {
  return new Promise((accept, reject) => {
    const child = spawn(exe, ["clap", ...args], {
      cwd: work,
      windowsHide: true,
      stdio: ["ignore", "pipe", "pipe"]
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8").on("data", chunk => { stdout += chunk; });
    child.stderr.setEncoding("utf8").on("data", chunk => { stderr += chunk; });
    const timer = setTimeout(() => child.kill(), 30000);
    child.once("error", error => {
      clearTimeout(timer);
      reject(error);
    });
    child.once("close", status => {
      clearTimeout(timer);
      accept({ status, stdout, stderr });
    });
  });
}

try {
  const built = spawnSync(clang, [
    "-shared", "-std=c11", "-Wall", "-Wextra", "-Werror",
    "-I", join(root, "plugins/vendor/clap/include"),
    join(thisDirectory, "fixture.c"), "-o", fixture
  ], common);
  assert.ifError(built.error);
  assert.equal(built.status, 0, built.stderr);

  const listed = success("list", fixture);
  assert.equal(listed.plugins.length, 8);
  assert.equal(listed.plugins[0].id, effect);
  assert.deepEqual(listed.plugins[0].clapVersion, [1, 2, 10]);
  const details = success("probe", fixture, effect);
  assert.equal(details.stereoEffect, true);
  assert.deepEqual(details.inputs.map(port => port.channels), [2]);
  assert.deepEqual(details.outputs.map(port => port.channels), [2]);
  assert.equal(details.parameters[0].id, 17);
  assert.equal(details.parameters[0].display, "1.0");
  assert.equal(details.parameters[1].readOnly, true);
  assert.equal(details.parameters[2].stepped, true);
  assert.equal(details.state, true);
  assert.equal(success("probe", fixture, id("mono")).stereoEffect, false);
  assert.equal(success("probe", fixture, id("realtime")).requiresRealtime, true);
  failure("plugin-id", "probe", fixture, "unknown");
  failure("extension", "list", "fixture.dll");
  failure("missing-file", "list", "unselected.clap");
  writeFileSync(join(work, "invalid.clap"), "no executable image");
  failure("load-library", "list", "invalid.clap");

  const n = 2051;
  const rate = 44100;
  const dry = "Dry 音.wav";
  const impulses = [
    [0, 0, 0.75], [1, 1, -0.75], [1023, 0, -0.25], [1024, 1, 0.125], [n - 1, 1, 0.5]
  ];
  inputWave(join(work, dry), rate, 2, n, impulses);
  inputWave(join(work, "mono.wav"), rate, 1, 1, []);

  const rendered = success("apply", fixture, effect, dry, "Wet 音.wav", "--param", "17=2", "--tail-frames", "5");
  assert.deepEqual(rendered.parameters, [{ id: 17, requested: 2, value: 2 }]);
  assert.equal(rendered.audio.latencyFrames, 3);
  assert.equal(rendered.audio.reportedTailFrames, 5);
  assert.equal(rendered.audio.frames, n + 5);
  assert.equal(rendered.audio.inputFrames, n);
  assert.equal(rendered.audio.overFullScaleSamples, 2);
  assert.equal(rendered.audio.clippedSamples, 0);
  assert.equal(rendered.audio.peak, 1.5);
  const wet = wave(join(work, "Wet 音.wav"));
  assert.equal(wet.rate, rate);
  assert.equal(wet.fact, n + 5);
  assert.equal(wet.format, 3);
  const dryAt = new Map(impulses.map(([frame, channel, sample]) => [2 * frame + channel, sample]));
  for (let frame = 0; frame < wet.frames; frame++) {
    for (let channel = 0; channel < 2; channel++) {
      const direct = dryAt.get(2 * frame + channel) ?? 0;
      const echo = dryAt.get(2 * (frame - 5) + channel) ?? 0;
      assert.equal(wet.sample(frame, channel), 2 * direct + 0.25 * echo, `frame ${frame} ch ${channel}`);
    }
  }

  const state = "状態.clap-state";
  assert.equal(success("save-state", fixture, effect, state, "--param", "17=2", "--param", "21=1").bytes, 16);
  const actualStateParams = success("probe", fixture, effect, "--state-in", state).parameters;
  assert.equal(actualStateParams[0].value, 2);
  assert.equal(actualStateParams[2].value, 1);
  assert.equal(success("apply", fixture, effect, dry, "recalled.wav", "--state-in", state, "--tail-frames", "5").stateLoaded, true);
  assert.deepEqual(readFileSync(join(work, "recalled.wav")), readFileSync(join(work, "Wet 音.wav")));
  success("apply", fixture, effect, dry, "override.wav", "--state-in", state, "--param", "17=1");
  const overridden = wave(join(work, "override.wav"));
  assert.equal(overridden.sample(0, 0), 0.75);
  assert.equal(overridden.frames, n);
  const pcm = success("apply", fixture, effect, dry, "pcm.wav", "--state-in", state, "--pcm24");
  assert.equal(pcm.audio.bitsPerSample, 24);
  assert.equal(pcm.audio.clippedSamples, 3);
  const pcmWave = wave(join(work, "pcm.wav"));
  assert.equal(pcmWave.sample(1, 1), -1);
  assert.equal(pcmWave.sample(n - 1, 1), 1 - 1 / 8388608);

  const absences = "absent.wav";
  const apply = (suffix = "effect", input = dry) => ["apply", fixture, id(suffix), input, absences];
  failure("stereo-required", ...apply("effect", "mono.wav"));
  failure("stereo-effect", ...apply("mono"));
  failure("read-only", ...apply(), "--param", "19=1");
  failure("stepped", ...apply(), "--param", "21=0.5");
  failure("out-of-range", ...apply(), "--param", "17=10");
  failure("unknown-parameter", ...apply(), "--param", "555=1");
  failure("duplicate-id", ...apply(), "--param", "17=1", "--param", "017=2");
  failure("parameter-value", ...apply(), "--param", "17=NaN");
  writeFileSync(join(work, "invalid.state"), Buffer.from([0, 1, 2]));
  failure("state-load", ...apply(), "--state-in", "invalid.state");
  failure("realtime-required", ...apply("realtime"));
  failure("process", ...apply("error"));
  failure("nonfinite-output", ...apply("nonfinite"));
  failure("restart", ...apply("restart"));
  failure("worker-exit", ...apply("exit"));
  failure("timeout", ...apply("slow"), "--timeout", "1");
  assert(!existsSync(join(work, absences)));

  const dryBytes = readFileSync(join(work, dry));
  failure("exists", "apply", fixture, effect, dry, dry);
  assert.deepEqual(readFileSync(join(work, dry)), dryBytes);
  const competing = await Promise.all([
    runInParallel("apply", fixture, effect, dry, "concurrent.wav"),
    runInParallel("apply", fixture, effect, dry, "concurrent.wav")
  ]);
  const succeeded = competing.filter(result => result.status === 0);
  const rejected = competing.filter(result => result.status !== 0);
  assert.equal(succeeded.length, 1, JSON.stringify(competing));
  assert.equal(rejected.length, 1, JSON.stringify(competing));
  assert(JSON.parse(rejected[0].stderr).errors.some(error => error.code === "exists"));
  assert.equal(wave(join(work, "concurrent.wav")).frames, n);
  assert(!readdirSync(work).some(name => name.startsWith(".aya-clap-")));

  const stemFrames = 8193;
  writeFileSync(join(work, "stem-export.json"), JSON.stringify({
    mode: "range",
    range: { unit: "frames", start: 0, end: stemFrames },
    format: "pcm24",
    targets: [{ kind: "track", id: "harmony" }]
  }));
  const exported = score("export", join(root, "examples/glass-tides.aya.json"), "stem-export.json", "stems");
  assert.equal(exported.status, 0, exported.stderr);
  const [stemFile] = JSON.parse(exported.stdout).files;
  assert(stemFile.samplePeak > 0);
  const stemPath = join("stems", stemFile.name);
  const processed = success("apply", fixture, effect, stemPath, "wet-stem.wav");
  assert.equal(processed.audio.sampleRate, 48000);
  assert.equal(processed.audio.frames, stemFrames);
  const stem = wave(join(work, stemPath));
  const wetStem = wave(join(work, "wet-stem.wav"));
  for (let frame = 0; frame < stemFrames; frame++) {
    for (let channel = 0; channel < 2; channel++) {
      const echo = frame >= 5 ? stem.sample(frame - 5, channel) * 0.25 : 0;
      assert.equal(wetStem.sample(frame, channel), Math.fround(stem.sample(frame, channel) + echo));
    }
  }
} catch (failure) {
  console.error(failure);
  process.exitCode = 1;
} finally {
  assert.equal(realpathSync(work).toLowerCase(), work.toLowerCase());
  assert.equal(dirname(work), scratchRoot);
  // The native rmSync can abort on Unicode paths on Windows (nodejs/node#56049).
  await rm(work, { recursive: true, force: true, maxRetries: 8, retryDelay: 125 });
}
if (!process.exitCode) {
  console.log("CLAP fixture passed: list, probe, latency, boundaries, echo, parameters, state, formats, isolation, output protection and Aya stem export");
}
