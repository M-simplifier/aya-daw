"""Exercise the installed score CLI against an independent FFmpeg meter."""

import argparse
import array
import json
import math
import re
import struct
import subprocess
import tempfile
import time
from pathlib import Path


def write_float_wav(path, rate, channels, seconds, voice, repeats=1):
    frames = round(seconds * rate)
    values = array.array("f", (voice(frame / rate, channel)
                               for frame in range(frames) for channel in range(channels)))
    if struct.pack("=I", 1) != struct.pack("<I", 1):
        values.byteswap()
    data = values.tobytes()
    with path.open("wb") as stream:
        stream.write(struct.pack("<4sI4s4sIHHIIHH4sII4sI", b"RIFF", 48 + len(data) * repeats,
                                 b"WAVE", b"fmt ", 16, 3, channels, rate, rate * channels * 4,
                                 channels * 4, 32, b"fact", 4, frames * repeats,
                                 b"data", len(data) * repeats))
        for _ in range(repeats):
            stream.write(data)


def cli(exe, *args):
    result = subprocess.run([exe, *args], capture_output=True, check=True, encoding="utf-8")
    return json.loads(result.stdout)


def oracle(exe, path):
    result = subprocess.run([exe, "-hide_banner", "-nostdin", "-threads", "1", "-filter_threads", "1",
                             "-i", str(path), "-af", "ebur128=peak=true", "-f", "null", "-"],
                            capture_output=True, check=True, encoding="utf-8", errors="replace")
    loudness = re.findall(r"Integrated loudness:\s*I:\s*(-?[\d.]+)\s*LUFS", result.stderr)
    peak = re.findall(r"True peak:\s*Peak:\s*(-?[\d.]+)\s*dBFS", result.stderr)
    if not loudness or not peak:
        raise AssertionError(result.stderr[-1200:])
    return float(loudness[-1]), float(peak[-1])


def compare(aya_score, ffmpeg, path):
    report = cli(aya_score, "analyze", str(path))["summary"]
    measured_lufs, measured_dbtp = oracle(ffmpeg, path)
    aya_lufs, aya_dbtp = report["integratedLufs"], report["truePeakDbtp"]
    print(f"{path.name:24} LUFS {aya_lufs:8.3f} / {measured_lufs:5.1f}"
          f"  dBTP {aya_dbtp:7.3f} / {measured_dbtp:5.1f}  (Aya / FFmpeg)")
    assert abs(aya_lufs - measured_lufs) <= 0.12
    assert abs(aya_dbtp - measured_dbtp) <= 0.35
    return report, measured_dbtp


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("aya_score", type=Path)
    parser.add_argument("ffmpeg", type=Path)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--long-seconds", type=int, default=0)
    args = parser.parse_args()
    args.work.mkdir(parents=True, exist_ok=True)
    aya_score, ffmpeg = args.aya_score.resolve(), args.ffmpeg.resolve()

    with tempfile.TemporaryDirectory(prefix="meter-", dir=args.work) as tmp:
        work = Path(tmp)
        gated = work / "weighted-gate.wav"
        edges = [1.5, 3, 4.6, 6.3, 8.4, 10]
        amplitudes = [0.00003, 0.17, 0.002, 0.08, 0.001, 0.11]

        def layered(time_s, channel):
            segment = next(i for i, edge in enumerate(edges) if time_s < edge)
            signal = 0.8 * math.sin(math.tau * 80 * time_s + channel)
            signal += 0.2 * math.sin(math.tau * 2900 * time_s)
            return signal * amplitudes[segment]

        write_float_wav(gated, 48000, 2, 10, layered)
        compare(aya_score, ffmpeg, gated)

        high_rate = work / "96k-mono.wav"
        def high_sample_rate(time_s, _):
            return (0.05 * math.sin(math.tau * 100 * time_s) + 0.01 * math.sin(math.tau * 9000 * time_s))

        write_float_wav(high_rate, 96000, 1, 2, high_sample_rate)
        compare(aya_score, ffmpeg, high_rate)

        intersample = work / "intersample.wav"
        def phase_shifted(time_s, channel):
            return ((-1) ** channel * 1.1 * min(1, 100 * min(time_s, 2 - time_s))
                    * math.sin(math.tau * 12000 * time_s + math.pi / 4))

        write_float_wav(intersample, 48000, 2, 2, phase_shifted)
        observed, independent_peak = compare(aya_score, ffmpeg, intersample)
        assert observed["samplePeakDbfs"] < -2 and independent_peak > 0

        lead = work / "lead.wav"
        background = work / "background.wav"
        write_float_wav(lead, 48000, 1, 2, lambda t, _: 0.08 * math.sin(math.tau * 440 * t))
        write_float_wav(background, 44100, 2, 2,
                        lambda t, _: 0.20 * math.sin(math.tau * (440 if 0.5 <= t < 1 else 1500) * t))
        comparison = cli(aya_score, "analyze", str(lead), str(background))["comparison"]
        [overlap] = comparison["maskingHighlights"]
        assert (overlap["startSeconds"], overlap["endSeconds"], overlap["bandIndex"]) == (0.5, 1, 3)
        assert overlap["foregroundMinusReferenceDb"] < -7

        request = work / "master.json"
        request.write_text(json.dumps({"targetLufs": -19, "ceilingDbtp": -1}), encoding="utf-8")
        mastered = work / "target.wav"
        result = cli(aya_score, "master", str(gated), str(request), str(mastered))
        reread, _ = compare(aya_score, ffmpeg, mastered)
        assert result["targetReached"] and result["after"] == reread

        request.write_text(json.dumps({"targetLufs": -3, "ceilingDbtp": -10}), encoding="utf-8")
        capped = work / "capped.wav"
        result = cli(aya_score, "master", str(intersample), str(request), str(capped))
        reread, independent_peak = compare(aya_score, ffmpeg, capped)
        assert result["peakLimited"] and not result["targetReached"]
        assert reread["truePeakDbtp"] <= -10 and independent_peak <= -10

        if args.long_seconds:
            long_wav = work / "long.wav"
            write_float_wav(long_wav, 48000, 2, 1,
                            lambda t, ch: 0.4 * math.sin(math.tau * 220 * t + ch), args.long_seconds)
            start = time.perf_counter()
            process = subprocess.run([aya_score, "analyze", str(long_wav), "+RTS", "-s", "-RTS"],
                                     capture_output=True, check=True, encoding="utf-8")
            result = json.loads(process.stdout)
            elapsed = time.perf_counter() - start
            assert result["summary"]["durationSeconds"] == args.long_seconds
            assert len(result["windows"]) == args.long_seconds * 2
            if args.long_seconds >= 3:
                assert abs(result["windows"][5]["shortTermLufs"] - result["summary"]["integratedLufs"]) < 0.05
            print(f"{args.long_seconds}s stereo at 48 kHz analyzed in {elapsed:.2f}s")
            for line in process.stderr.splitlines():
                if "maximum residency" in line or "total memory in use" in line:
                    print(line.strip())


if __name__ == "__main__":
    main()
