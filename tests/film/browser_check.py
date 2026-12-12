"""Run a hidden Chromium and an isolated, low-volume Aya against synthetic film and sound."""

import argparse
from array import array
import base64
from contextlib import contextmanager
import json
import math
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
from urllib.request import Request, urlopen
import wave

from playwright.sync_api import expect, sync_playwright


ROOT = Path(__file__).resolve().parents[2]
HIDDEN = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0


def fixtures(browser, ffmpeg, work):
    page = browser.new_page()
    frames = page.evaluate("""() => {
        const canvas = document.createElement('canvas');
        canvas.width = 160;
        canvas.height = 90;
        const paint = canvas.getContext('2d');
        return ['#b62623', '#245994', '#51924c'].map(color => {
            paint.fillStyle = color;
            paint.fillRect(0, 0, 160, 90);
            return canvas.toDataURL('image/jpeg').split(',')[1];
        });
    }""")
    page.close()
    red, blue, green = map(base64.b64decode, frames)
    film = work / "synthetic-film.webm"
    subprocess.run([
        ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-f", "image2pipe", "-framerate", "30",
        "-vcodec", "mjpeg", "-i", "pipe:0", "-c:v", "libvpx", "-g", "15", "-f", "webm", str(film),
    ], input=red * 300 + blue * 600 + green * 390, creationflags=HIDDEN, check=True)
    ambience = work / "synthetic-reference.wav"
    rate = 24000
    samples = array("h", (int(240 * math.sin(i * 2 * math.pi * 79 / rate)) for i in range(43 * rate)))
    with wave.open(str(ambience), "wb") as audio:
        audio.setparams((1, 2, rate, 0, "NONE", "not compressed"))
        audio.writeframes(samples.tobytes())
    return film, ambience


def synthetic_project():
    project = json.loads((ROOT / "examples/empty.aya.json").read_text(encoding="utf-8"))
    project.update(name="Headless film comparison", tempo=120, lengthBeats=96, masterGain=0.004)
    track = project["tracks"][0]
    track["patch"]["delaySend"] = 0
    project["patterns"] = [{
        "id": "p-cue", "name": "Cue", "length": 4, "generator": None, "transforms": [],
        "notes": [{"id": f"n-{beat}", "start": beat, "duration": 0.92, "pitch": 68 + beat, "velocity": 0.5}
                  for beat in range(4)],
    }]
    project["clips"] = [{
        "id": "c-cue", "trackId": track["id"], "patternId": "p-cue",
        "start": 0, "length": 96, "transpose": 0, "gain": 1,
    }]
    return project


@contextmanager
def native_host(executable, work):
    app = work / "app"
    shutil.copytree(ROOT / "web", app / "web")
    state = app / ".work"
    state.mkdir()
    recovery = state / "recovery.aya.json"
    recovery.write_text(json.dumps(synthetic_project()), encoding="utf-8")
    endpoint = state / "endpoint.json"
    url = None
    with (work / "aya.log").open("wb") as log:
        child = subprocess.Popen([str(executable), "--root", str(app), "--port", "0"], cwd=app,
                                 stdout=log, stderr=subprocess.STDOUT, creationflags=HIDDEN)
        try:
            for _ in range(180):
                if endpoint.is_file():
                    url = json.loads(endpoint.read_text(encoding="utf-8"))["url"]
                    break
                if child.poll() is not None:
                    raise RuntimeError((work / "aya.log").read_text(encoding="utf-8", errors="replace"))
                time.sleep(0.1)
            if url is None:
                raise RuntimeError("Aya did not start in the isolated working directory")
            yield url, recovery
        finally:
            if url and child.poll() is None:
                for route, body in [("transport", b'{"action":"stop"}'), ("shutdown", b"{}")]:
                    try:
                        with urlopen(Request(f"{url}/api/{route}", data=body,
                                             headers={"Content-Type": "application/json"}), timeout=2):
                            pass
                    except OSError:
                        pass
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=5)


def media_snapshot(page):
    return page.evaluate("""async () => {
        const before = performance.now();
        const status = await (await fetch('/api/status')).json();
        const video = document.querySelector('#film-picture');
        const audio = document.querySelector('#film-ambience');
        const [minutes, seconds] = document.querySelector('#film-time').textContent.split(':').map(Number);
        return {status, video:video.currentTime, audio:audio.currentTime, time:minutes*60+seconds,
                frame:window.presentedFilmFrame ?? null, roundTrip:performance.now()-before,
                paused:[video.paused,audio.paused], seeking:[video.seeking,audio.seeking]};
    }""")


def measure(page, count=34):
    samples = []
    for _ in range(count):
        samples.append(media_snapshot(page))
        page.wait_for_timeout(38)
    return samples


def native_seconds(sample):
    return sample["status"]["frame"] / sample["status"]["sampleRate"]


def p90(numbers):
    return sorted(numbers)[int((len(numbers) - 1) * 0.9)]


def report_tracking(samples, label, period=None):
    def phase_difference(a, b):
        delta = a - b
        return (delta + period / 2) % period - period / 2 if period else delta

    phase_errors = {}
    for key, first, second in [
        ("UI/native", lambda s: s["time"], native_seconds),
        ("video/UI", lambda s: s["video"] + 0.25, lambda s: s["time"]),
        ("ambience/UI", lambda s: s["audio"] - 0.175, lambda s: s["time"]),
        ("video/native", lambda s: s["video"] + 0.25, native_seconds),
        ("ambience/native", lambda s: s["audio"] - 0.175, native_seconds),
        ("presented-frame/native", lambda s: s["frame"] + 0.25, native_seconds),
    ]:
        values = [abs(phase_difference(first(sample), second(sample))) for sample in samples]
        phase_errors[key] = round(p90(values) * 1000, 1)
    print(f"{label} p90 ms: {phase_errors}; API RTT {p90([s['roundTrip'] for s in samples]):.1f} ms", flush=True)
    return phase_errors


def inspect_studio(page, url, film, ambience, recovery):
    outbound, uploads, errors, seeks = [], [], [], []

    def observe_request(request):
        if not request.url.startswith((url + "/", "blob:", "data:")):
            outbound.append(request.url)
        if request.url == url + "/api/transport" and request.method == "POST":
            body = request.post_data_json
            if body.get("action") == "seek":
                seeks.append(body)
        body = request.post_data or ""
        if film.name in body or ambience.name in body or request.url == url + "/api/assets/wav":
            uploads.append(request.url)

    page.on("request", observe_request)
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.add_init_script("localStorage.setItem('aya.welcomed.v1','1')")
    response = page.goto(url)
    assert "media-src 'self' blob:" in response.headers["content-security-policy"]
    expect(page.locator("#app")).to_have_attribute("aria-busy", "false")
    expect(page.locator("#project-name")).to_have_value("Headless film comparison")
    page.locator("#tab-film").click()
    expect(page.locator("#film-root")).to_be_visible()
    expect(page.locator("#film-play")).to_be_enabled()
    page.locator("#film-picture").evaluate("""media => {
        const frame = (now, metadata) => {
            window.presentedFilmFrame = metadata.mediaTime;
            media.requestVideoFrameCallback(frame);
        };
        media.requestVideoFrameCallback(frame);
    }""")
    page.locator('[data-film-track="video"] input[type=file]').set_input_files(film)
    page.locator('[data-film-track="ambience"] input[type=file]').set_input_files(ambience)
    page.wait_for_function("""() => document.querySelector('#film-picture').readyState >= 2 &&
        document.querySelector('#film-ambience').readyState >= 2""")
    for selector in ("#film-picture", "#film-ambience"):
        assert page.locator(selector).evaluate("media => media.src.startsWith('blob:')")
        assert abs(page.locator(selector).evaluate("media => media.duration") - 43) < 0.15

    def locate(seconds):
        page.locator("#film-seconds").fill(str(seconds))
        page.locator('#film-locate button[type=submit]').click()

    for index, (seconds, label) in enumerate(zip([0, 1.2, 15.2, 40.2], ["In", "Cut", "Turn", "Out"])):
        page.locator("#film-seconds").fill(str(seconds))
        page.locator("#film-mark").click()
        name = page.locator("#film-markers li input").nth(index)
        name.fill(label)
        name.press("Enter")
        expect(name).to_have_value(label)
    expected_times = ["00:00.000", "00:01.200", "00:15.200", "00:40.200"]
    assert page.locator(".film-marker-jump").all_text_contents() == expected_times
    page.locator(".film-marker-jump").last.click()
    expect(page.locator("#film-time")).to_have_text("00:40.200")
    page.wait_for_function("""() => {
        const v = document.querySelector('#film-picture');
        if (v.seeking || Math.abs(v.currentTime - 40.2) > 0.002) return false;
        const c = document.createElement('canvas');
        c.width = c.height = 1;
        const g = c.getContext('2d');
        g.drawImage(v, 0, 0, 1, 1);
        const [r, green, b] = g.getImageData(0, 0, 1, 1).data;
        return green > r + 20 && green > b + 20;
    }""")
    page.wait_for_function("""async () => {
        const status = await (await fetch('/api/status')).json();
        return status.frame === 1929600;
    }""")
    page.locator(".film-marker-jump").nth(1).click()
    expect(page.locator("#film-time")).to_have_text("00:01.200")
    for kind, offset in [("video", ".250"), ("ambience", "-.175")]:
        field = page.locator(f'[data-film-track="{kind}"] [data-film-offset]')
        field.fill(offset)
        field.press("Tab")
    page.wait_for_function("""() => Math.abs(document.querySelector('#film-picture').currentTime - 0.95) < 0.002 &&
        Math.abs(document.querySelector('#film-ambience').currentTime - 1.375) < 0.002""")
    print("PASS real video decode, exact cues, frame seek and independent signed offsets", flush=True)

    page.wait_for_function("""async () => {
        const status = await (await fetch('/api/status')).json();
        return status.frame === 57600;
    }""")
    old = len(seeks)
    scrub = page.locator("#film-scrub")
    scrub.scroll_into_view_if_needed()
    ruler = scrub.bounding_box()
    x, y, width = ruler["x"], ruler["y"] + ruler["height"] / 2, ruler["width"]
    start = [x + width * 0.15, y]
    assert scrub.evaluate("(slider, pos) => document.elementFromPoint(...pos) === slider", start)
    page.mouse.move(*start)
    page.mouse.down()
    page.mouse.move(x + width * 0.67, y, steps=8)
    page.wait_for_function("""() => {
        const picture = document.querySelector('#film-picture');
        return !picture.seeking && picture.currentTime > 28;
    }""")
    preview_seconds = scrub.evaluate("slider => slider.valueAsNumber")
    assert media_snapshot(page)["status"]["frame"] == 57600
    assert len(seeks) == old, seeks[old:]
    page.mouse.up()
    page.wait_for_function("""async frame => {
        const status = await (await fetch('/api/status')).json();
        return status.frame === frame;
    }""", arg=round(preview_seconds * 48000))
    page.wait_for_timeout(300)
    assert len(seeks) == old + 1, seeks[old:]
    print("PASS drag previews locally and sends one seek on release", flush=True)

    locate(1.2)
    expect(page.locator("#film-time")).to_have_text("00:01.200")
    page.locator("#film-play").click()
    page.wait_for_function("""() => !document.querySelector('#film-picture').paused &&
        !document.querySelector('#film-ambience').paused""", timeout=4500)
    page.wait_for_timeout(230)
    steady = report_tracking(measure(page), "Continuous")
    assert steady["video/native"] < 115 and steady["ambience/native"] < 115, steady
    page.locator("#film-play").click()
    page.wait_for_function("""async () => !(await (await fetch('/api/status')).json()).playing""")

    page.locator("#film-loop-box summary").click()
    page.locator("#film-loop-start").fill("1.2")
    page.locator("#film-loop-end").fill("1.8")
    page.locator('#film-loop button[type=submit]').click()
    expect(page.locator("#film-loop-state")).to_have_text("有効")
    expect(page.locator("#loop-enabled")).to_be_checked()
    locate(1.2)
    expect(page.locator("#film-time")).to_have_text("00:01.200")
    page.locator("#film-play").click()
    page.wait_for_function("""() => !document.querySelector('#film-picture').paused &&
        !document.querySelector('#film-ambience').paused""", timeout=4500)
    samples = measure(page)
    assert all(sample["status"]["playing"] for sample in samples)
    assert max(max(sample["status"]["peakL"], sample["status"]["peakR"]) for sample in samples) > 0
    clock = [native_seconds(sample) for sample in samples]
    assert all(1.199 <= seconds <= 1.801 for seconds in clock), clock
    assert any(a - b > 0.3 for a, b in zip(clock, clock[1:])), clock
    looping = report_tracking(samples, "Loop-phase", period=0.6)
    assert looping["video/native"] < 115 and looping["ambience/native"] < 115, looping
    interior = [sample for sample in samples if 1.34 < native_seconds(sample) < 1.75]
    assert len(interior) >= 5
    report_tracking(interior, "Loop interior", period=0.6)
    for track, offset in [("video", 0.25), ("audio", -0.175)]:
        mapped = [sample[track] + offset for sample in samples]
        assert any(a - b > 0.3 for a, b in zip(mapped, mapped[1:])), (track, mapped)
    page.locator("#tab-pattern").click()
    page.wait_for_timeout(180)
    assert not page.locator("#film-ambience").evaluate("media => media.paused")
    page.locator("#tab-film").click()
    page.locator("#film-play").click()
    page.wait_for_function("""() => document.querySelector('#film-picture').paused &&
        document.querySelector('#film-ambience').paused""")
    page.wait_for_function("""async () => !(await (await fetch('/api/status')).json()).playing""")
    print("PASS native DSP meter, looping transport, in-app tab change and paused references", flush=True)

    page.locator('[data-film-track="ambience"] [data-film-level]').evaluate("""input => {
        input.value = '27';
        input.dispatchEvent(new Event('input', {bubbles:true}));
    }""")
    page.locator('[data-film-track="ambience"] [data-film-mute]').click()
    assert page.locator("#film-ambience").evaluate("audio => audio.volume === 0.27 && audio.muted")
    with page.expect_download() as saved:
        page.locator("#film-save-settings").click()
    sync_file = saved.value.path()
    settings = json.loads(sync_file.read_text(encoding="utf-8"))
    assert settings == {
        "version": 1,
        "video": {"offset": 0.25, "volume": 0, "muted": False},
        "ambience": {"offset": -0.175, "volume": 0.27, "muted": True},
    }, settings
    page.locator('[data-film-track="ambience"] [data-film-mute]').click()
    page.locator("#film-settings-file").set_input_files(sync_file)
    page.wait_for_function("() => document.querySelector('#film-ambience').muted")
    recovered = json.loads(recovery.read_text(encoding="utf-8"))
    assert sorted(marker["seconds"] for marker in recovered["conductor"]["markers"]) == [0, 1.2, 15.2, 40.2]
    assert recovered["loop"] == {"enabled": True, "start": 2.4, "end": 3.6}, recovered["loop"]
    page.locator("#film-loop-off").click()
    page.evaluate("""() => {
        // Submit the tempo edit and time locate before the debounced compile runs.
        const tempo = document.querySelector('#tempo');
        tempo.value = '100';
        tempo.dispatchEvent(new Event('change', {bubbles:true}));
        const position = document.querySelector('#film-seconds');
        position.value = '15.2';
        position.dispatchEvent(new Event('input', {bubbles:true}));
        document.querySelector('#film-locate').requestSubmit();
    }""")
    page.wait_for_function("""async () => {
        const status = await (await fetch('/api/status')).json();
        return status.frame === 729600;
    }""")
    expect(page.locator("#film-time")).to_have_text("00:15.200")
    print("PASS seconds seek after a tempo edit waiting for compilation", flush=True)
    assert not errors, errors
    assert not outbound and not uploads, (outbound, uploads)
    print("PASS separate local sync settings with no attachment paths or outbound requests", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aya", type=Path, required=True)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--chromium", help="Use an installed Chromium executable")
    args = parser.parse_args()
    work_root = ROOT / ".work/renew/film"
    work_root.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="browser-", dir=work_root))
    print(work, flush=True)
    with sync_playwright() as tool:
        browser = tool.chromium.launch(headless=True, args=["--mute-audio"], executable_path=args.chromium)
        film, ambience = fixtures(browser, args.ffmpeg, work)
        with native_host(args.aya.resolve(), work) as (url, recovery):
            page = browser.new_page(viewport={"width": 1350, "height": 900})
            try:
                inspect_studio(page, url, film, ambience, recovery)
            finally:
                page.close()
        browser.close()


if __name__ == "__main__":
    main()
