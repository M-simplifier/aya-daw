import {changePoint, clockLabel as formatFilmTime, decimal} from './conductor.js';

export {formatFilmTime};

const tracks = [
  { id: 'video', label: '映像', accept: 'video/*,.mp4,.webm,.mov,.m4v,.mkv' },
  { id: 'ambience', label: '環境音', accept: 'audio/*,.wav,.mp3,.m4a,.ogg,.opus,.flac' },
];

const milliseconds = seconds => Math.round(seconds * 1000);
const millisecondSeconds = seconds => milliseconds(seconds) / 1000;
const clamp = (n, low, high) => Math.max(low, Math.min(n, high));
const finite = value => typeof value === 'number' && Number.isFinite(value);
const newSettings = () => ({
  version: 1,
  video: { offset: 0, volume: 0, muted: false },
  ambience: { offset: 0, volume: 0.5, muted: false },
});

// A positive offset places the start of the file later on the song's timeline.
export function filmMediaPosition(songSeconds, offset, duration) {
  const seconds = songSeconds - offset;
  return { seconds: clamp(seconds, 0, duration), inRange: seconds >= 0 && seconds < duration };
}

export function filmRate(errorSeconds, acquiringAudio = false) {
  const outsideDeadZone = Math.max(0, Math.abs(errorSeconds) - (acquiringAudio ? 0.008 : 0.015));
  const correction = Math.min(acquiringAudio ? 0.12 : 0.04, outsideDeadZone * (acquiringAudio ? 3 : 0.8));
  return Math.round((1 + Math.sign(errorSeconds) * correction) * 1000) / 1000;
}

export function decodeFilmSettings(value) {
  const badSettings = () => new Error('同期設定の形式を確認してください。');
  if (value?.version !== 1) throw badSettings();
  const settings = newSettings();
  for (const { id } of tracks) {
    const media = value[id];
    if (!finite(media?.offset) || !finite(milliseconds(media.offset)) ||
        !finite(media.volume) || media.volume < 0 || media.volume > 1 ||
        typeof media.muted !== 'boolean') throw badSettings();
    settings[id] = { offset: millisecondSeconds(media.offset), volume: media.volume, muted: media.muted };
  }
  return settings;
}

function trackMarkup({ id, label, accept }) {
  return `
    <section class="film-track" data-film-track="${id}" aria-label="${label}">
      <div class="film-track-file">
        <span>${label}</span>
        <span class="film-file-name" data-film-file-name>未選択</span>
        <input type="file" data-film-file accept="${accept}" hidden>
        <button type="button" data-film-choose aria-label="${label}ファイルを選ぶ">開く</button>
        <button type="button" data-film-eject aria-label="${label}のリンクを外す" hidden>×</button>
      </div>
      <div class="film-track-mix">
        <button type="button" data-film-mute aria-label="${label}をミュート" aria-pressed="false">消音</button>
        <label class="film-level">
          <input type="range" data-film-level min="0" max="100" step="1" aria-label="${label}の音量">
          <output data-film-percent></output>
        </label>
        <label class="film-offset" title="素材の先頭を置く曲の時刻。負の値では素材の途中から始まります。">
          遅れ（秒）<input type="number" data-film-offset step="0.001"
            inputmode="decimal" aria-label="${label}の遅れ（秒）">
        </label>
      </div>
      <p class="film-media-error" data-film-media-error aria-live="polite" hidden></p>
    </section>`;
}

export function mountFilm(root, host) {
  const query = selector => root.querySelector(selector);
  const doc = root.ownerDocument;
  const win = doc.defaultView;
  root.classList.add('film-panel');
  root.innerHTML = `
    <div class="film-stage">
      <video id="film-picture" playsinline preload="auto" disablepictureinpicture disableremoteplayback hidden></video>
      <p id="film-picture-state">映像ファイルを開いて試写</p>
    </div>
    <audio id="film-ambience" preload="auto" disableremoteplayback></audio>
    <div class="film-transport">
      <button type="button" id="film-play">▶ 再生</button>
      <div class="film-time"><output id="film-time" aria-live="off">00:00.000</output><span id="film-total"></span></div>
    </div>
    <div class="film-ruler">
      <input type="range" id="film-scrub" min="0" max="0" value="0" step="0.001" aria-label="曲の再生位置（秒）">
      <div class="film-pips" id="film-pips" aria-hidden="true"></div>
    </div>
    <form class="film-locate" id="film-locate">
      <label>位置（秒） <input type="number" id="film-seconds" min="0" step="0.001" value="0" inputmode="decimal"></label>
      <button type="submit">移動</button>
      <button type="button" id="film-mark">目印を追加</button>
    </form>
    ${tracks.map(trackMarkup).join('')}
    <button type="button" id="film-authorize" hidden>参照メディアの再生を許可</button>
    <details class="film-fold" id="film-marker-box">
      <summary>目印 <span id="film-marker-count"></span></summary>
      <ul class="film-markers" id="film-markers"></ul>
    </details>
    <details class="film-fold" id="film-loop-box">
      <summary>ループ（曲と共通） <span id="film-loop-state"></span></summary>
      <form id="film-loop">
        <label>開始（秒） <input type="number" id="film-loop-start" min="0" step="0.001" inputmode="decimal"></label>
        <button type="button" id="film-loop-capture-start">現在位置</button>
        <label>終了（秒） <input type="number" id="film-loop-end" min="0" step="0.001" inputmode="decimal"></label>
        <button type="button" id="film-loop-capture-end">現在位置</button>
        <button type="submit">この範囲を反復</button>
        <button type="button" id="film-loop-off">反復を解除</button>
      </form>
    </details>
    <div class="film-settings">
      <button type="button" id="film-save-settings">同期設定を保存</button>
      <button type="button" id="film-open-settings">同期設定を開く</button>
      <input type="file" id="film-settings-file" accept=".json,application/json" hidden>
    </div>
    <p class="film-privacy">素材はこの画面で参照します。目印は曲に、遅れと音量は同期設定に保存できます。</p>`;

  const playButton = query('#film-play');
  const unlockButton = query('#film-authorize');
  const position = query('#film-time');
  const total = query('#film-total');
  const scrub = query('#film-scrub');
  const secondsInput = query('#film-seconds');
  const pictureState = query('#film-picture-state');
  const startInput = query('#film-loop-start');
  const endInput = query('#film-loop-end');
  const markerList = query('#film-markers');
  const pips = query('#film-pips');
  const settingsFile = query('#film-settings-file');
  const sources = tracks.map(track => {
    const panel = query(`[data-film-track="${track.id}"]`);
    const field = name => panel.querySelector(`[data-film-${name}]`);
    return {
      ...track, media: query(track.id === 'video' ? '#film-picture' : '#film-ambience'),
      file: field('file'), choose: field('choose'), eject: field('eject'), name: field('file-name'),
      offset: field('offset'), level: field('level'), percent: field('percent'), mute: field('mute'),
      error: field('media-error'), url: null, blocked: false, failed: false, forceSeek: false, playingPromise: null,
      seekLead: 0, acquisition: null,
    };
  });
  let settings = newSettings();
  let clock = { seconds: 0, playing: false, time: win.performance.now() };
  let visible = !root.hidden;
  let length = 0;
  let loop = null;
  let markers = [];
  let lastProject;
  let scrubPointer = null;
  let scrubSeconds = null;
  let scrubDirty = false;
  let secondsEdited = false;
  let seekTarget = null;
  let seeking = false;
  let playPending = false;
  let generation = 0;
  let latestSettingsRead = 0;

  const report = error => host.notice(error?.message ?? String(error));
  const on = (node, event, handler) => node.addEventListener(event, handler);
  const listen = (selector, event, handler) => on(query(selector), event, handler);
  const run = async callback => {
    try { await callback(); } catch (error) { report(error); }
  };
  const say = (node, text) => { if (node.textContent !== text) node.textContent = text; };
  const displayedSeconds = () => scrubSeconds ?? seekTarget?.seconds ?? clock.seconds;
  const canTransport = () => host.canTransport?.() !== false;
  const setMediaRate = (media, rate) => { if (media.playbackRate !== rate) media.playbackRate = rate; };

  function syncTransportControls() {
    if (!visible) return;
    const seconds = displayedSeconds();
    say(playButton, clock.playing ? 'Ⅱ 一時停止' : '▶ 再生');
    playButton.disabled = playPending || !canTransport();
    say(position, formatFilmTime(seconds));
    if (scrubPointer === null) scrub.value = String(clamp(seconds, 0, length));
    if (!secondsEdited && secondsInput !== doc.activeElement) secondsInput.value = String(millisecondSeconds(seconds));
    unlockButton.hidden = !sources.some(source => source.blocked);
  }

  function updateMediaControls(source) {
    const state = settings[source.id];
    const volume = Math.round(state.volume * 100);
    source.offset.value = String(state.offset);
    source.level.value = String(volume);
    say(source.percent, `${volume}%`);
    source.mute.setAttribute('aria-pressed', String(state.muted));
    source.media.volume = state.volume;
    source.media.muted = state.muted || state.volume === 0;
    source.eject.hidden = !source.url;
  }

  function showMediaError(source, message) {
    say(source.error, message);
    source.error.hidden = !message;
  }

  function startMedia(source) {
    if (source.playingPromise || source.blocked || source.failed || !source.media.paused) return;
    const url = source.url;
    const attempt = source.media.play();
    source.playingPromise = attempt;
    attempt.catch(error => {
      if (source.url !== url || error.name === 'AbortError') return;
      if (error.name === 'NotAllowedError') source.blocked = true;
      else {
        source.failed = true;
        showMediaError(source, `${source.label}を再生できませんでした。`);
      }
      syncTransportControls();
    }).finally(() => {
      if (source.playingPromise === attempt) source.playingPromise = null;
    });
  }

  function updateMedia(source, forced = false) {
    const media = source.media;
    const state = settings[source.id];
    const seconds = displayedSeconds();
    const ready = source.url && !media.error && media.readyState > 0 && finite(media.duration) && media.duration > 0;
    const time = ready && filmMediaPosition(seconds, state.offset, media.duration);
    if (source.id === 'video') {
      media.hidden = !time?.inRange;
      pictureState.hidden = !media.hidden;
      if (!source.url) say(pictureState, '映像ファイルを開いて試写');
      else if (media.error) say(pictureState, '映像を開けませんでした');
      else if (!ready) say(pictureState, '映像を読み込み中…');
      else if (seconds < state.offset) say(pictureState, '映像の開始前');
      else say(pictureState, '映像の終了後');
    }
    const playing = clock.playing && scrubSeconds === null && seekTarget === null && !doc.hidden;
    if (!time?.inRange) {
      if (!media.paused) media.pause();
      source.acquisition = null;
      source.forceSeek = true;
      return;
    }
    if (!playing) {
      if (!media.paused) media.pause();
      source.acquisition = null;
    }
    // Audio stays paused while the picture is scrubbed.
    if (source.id === 'ambience' && scrubSeconds !== null) return;
    const difference = time.seconds - media.currentTime;
    const starting = playing && media.paused && !source.blocked && !source.failed;
    const align = source.forceSeek || forced || media.ended || starting;
    const phase = source.acquisition;
    const age = phase ? clock.time - phase.since : Infinity;
    const acquiringAudio = age < 650;
    const hardSeek = !acquiringAudio && !media.seeking && Math.abs(difference) >= 0.100;
    if (align || !playing || hardSeek) {
      let target = time.seconds;
      if (source.id === 'ambience' && playing) {
        // Learn how far this decoder falls behind after a seek during play.
        // Aim for the expected resumption position, staying in this loop/clip.
        const atLoop = loop?.enabled && seconds >= loop.start && seconds < loop.end;
        const end = Math.min(media.duration, (atLoop ? loop.end : length) - state.offset);
        const lead = Math.min(source.seekLead, Math.max(0, end - target - 0.001));
        source.acquisition = { since: clock.time, lead, sampled: false };
        target += lead;
      }
      if (Math.abs(target - media.currentTime) >= 0.001) media.currentTime = target;
      setMediaRate(media, 1);
    } else if (!media.seeking) {
      if (acquiringAudio && age >= 90 && !phase.sampled && media.readyState >= 2) {
        const observed = clamp(phase.lead + difference, 0, 0.090);
        source.seekLead = source.seekLead * 0.25 + observed * 0.75;
        phase.sampled = true;
      }
      setMediaRate(media, playing ? filmRate(difference, acquiringAudio) : 1);
    }
    source.forceSeek = false;
    if (playing) startMedia(source);
  }

  function updateAllMedia(forced = false) {
    for (const source of sources) updateMedia(source, forced);
    syncTransportControls();
  }

  function unlinkMedia(source) {
    source.media.pause();
    source.media.removeAttribute('src');
    source.media.load();
    if (source.url) win.URL.revokeObjectURL(source.url);
    source.url = null;
    source.blocked = false;
    source.failed = false;
    source.seekLead = 0;
    source.acquisition = null;
    source.playingPromise = null;
    source.name.removeAttribute('title');
    say(source.name, '未選択');
    showMediaError(source, '');
    updateMediaControls(source);
    updateAllMedia();
  }

  function attachMedia(source, file) {
    unlinkMedia(source);
    source.url = win.URL.createObjectURL(file);
    source.forceSeek = true;
    source.media.src = source.url;
    source.name.title = file.name;
    say(source.name, file.name);
    updateMediaControls(source);
    updateAllMedia();
  }

  function showScale() {
    scrub.max = String(length);
    say(total, `/ ${formatFilmTime(length)}`);
    const points = doc.createDocumentFragment();
    const percentage = seconds => `${clamp(seconds / length, 0, 1) * 100}%`;
    if (length > 0 && loop?.enabled) {
      const band = doc.createElement('span');
      band.className = 'film-loop-band';
      band.style.left = percentage(loop.start);
      band.style.width = percentage(Math.max(0, loop.end - loop.start));
      points.append(band);
    }
    if (length > 0) for (const marker of markers) {
      if (marker.seconds > length + 0.0005) break;
      const tick = doc.createElement('span');
      tick.className = 'film-marker-tick';
      tick.style.left = percentage(marker.seconds);
      points.append(tick);
    }
    pips.replaceChildren(points);
  }

  function showMarkers() {
    const rows = doc.createDocumentFragment();
    for (const marker of markers) {
      const item = doc.createElement('li');
      const jump = doc.createElement('button');
      jump.type = 'button';
      jump.className = 'film-marker-jump';
      jump.textContent = formatFilmTime(marker.seconds);
      jump.disabled = marker.seconds > length + 0.0005;
      if (jump.disabled) jump.title = '曲の長さを延ばすと移動できます';
      on(jump, 'click', () => requestSeek(marker.seconds));
      const name = doc.createElement('input');
      name.value = marker.name;
      name.maxLength = 200;
      name.setAttribute('aria-label', `${jump.textContent} の目印の名前`);
      on(name, 'keydown', event => { if (event.key === 'Enter') name.blur(); });
      on(name, 'change', () => void run(async () => {
        const unit = marker.secondsOnDisk == null ? 'beat' : 'seconds';
        try {
          await editMarker(marker.name, { name: name.value, unit, value: marker.secondsOnDisk ?? marker.beatOnDisk });
        } finally {
          if (name.isConnected) name.value = marker.name;
        }
      }));
      const remove = doc.createElement('button');
      remove.type = 'button';
      remove.textContent = '×';
      remove.setAttribute('aria-label', `${jump.textContent} の目印を削除`);
      on(remove, 'click', () => void run(() => editMarker(marker.name, null)));
      item.append(jump, name, remove);
      rows.append(item);
    }
    markerList.replaceChildren(rows);
    say(query('#film-marker-count'), String(markers.length));
  }

  async function editMarker(previousName, next) {
    await host.edit('映像の目印', project => {
      const rows = project.conductor?.markers ?? [];
      const index = rows.findIndex(marker => marker.name === previousName);
      if (previousName !== null && index < 0) return;
      project.conductor = changePoint(project, 'markers', index, next).conductor;
    });
    readProject();
  }

  function readProject() {
    const project = host.project();
    if (project === lastProject) return;
    lastProject = project;
    const seconds = project ? host.beatToSec(project.lengthBeats) : 0;
    const nextLength = finite(seconds) && seconds > 0 ? seconds : 0;
    const nextLoop = project?.loop && {
      enabled: project.loop.enabled,
      start: host.beatToSec(project.loop.start),
      end: host.beatToSec(project.loop.end),
    };
    const loopChanged = nextLoop?.enabled !== loop?.enabled || nextLoop?.start !== loop?.start || nextLoop?.end !== loop?.end;
    if (loopChanged) {
      loop = nextLoop;
      startInput.value = String(millisecondSeconds(loop?.start ?? 0));
      endInput.value = String(millisecondSeconds(loop?.end ?? 0));
      say(query('#film-loop-state'), loop?.enabled ? '有効' : '');
      query('#film-loop-off').disabled = !loop?.enabled;
    }
    const nextMarkers = (project?.conductor?.markers ?? []).map(({ name, seconds: secondsOnDisk, beat: beatOnDisk }) => ({
      name, secondsOnDisk, beatOnDisk,
      seconds: secondsOnDisk == null ? host.beatToSec(decimal(beatOnDisk)) : decimal(secondsOnDisk),
    })).sort((a, b) => a.seconds - b.seconds);
    const markersChanged = nextMarkers.length !== markers.length || nextMarkers.some((marker, i) =>
      marker.name !== markers[i].name || marker.seconds !== markers[i].seconds ||
      marker.secondsOnDisk !== markers[i].secondsOnDisk || marker.beatOnDisk !== markers[i].beatOnDisk);
    const lengthChanged = length !== nextLength;
    if (!lengthChanged && !markersChanged && !loopChanged) return;
    length = nextLength;
    markers = nextMarkers;
    if (markersChanged || lengthChanged) showMarkers();
    showScale();
  }

  function update(sample) {
    readProject();
    visible = sample.visible ?? !root.hidden;
    const now = win.performance.now();
    const seconds = finite(sample.seconds) ? sample.seconds : host.beatToSec(sample.beat ?? 0);
    const playing = !!sample.playing && canTransport();
    const next = { seconds: Math.max(0, finite(seconds) ? seconds : 0), playing, time: now, revision: sample.revision };
    const elapsed = (now - clock.time) / 1000;
    const wrapped = loop?.enabled && clock.seconds > next.seconds &&
      clock.seconds >= loop.end - elapsed - 0.015 && next.seconds <= loop.start + elapsed + 0.015;
    const jumped = Math.abs(next.seconds - clock.seconds - (clock.playing ? elapsed : 0)) > 0.075;
    const force = wrapped || jumped || playing !== clock.playing || sample.revision !== clock.revision;
    clock = next;
    updateAllMedia(force);
  }

  async function sendSeek() {
    if (seeking || !seekTarget) return;
    const target = seekTarget;
    seeking = true;
    try {
      if (host.seekSeconds) await host.seekSeconds(target.seconds);
      else await host.seek(clamp(host.secToBeat(target.seconds), 0, host.project().lengthBeats));
    } catch (error) {
      if (seekTarget === target) report(error);
    } finally {
      if (seekTarget === target) seekTarget = null;
      seeking = false;
      updateAllMedia(true);
      void sendSeek();
    }
  }

  function requestSeek(seconds) {
    if (!finite(seconds) || seconds < 0 || seconds > length + 0.0005) {
      report('移動先を曲の範囲内にしてください。');
      return;
    }
    if (!canTransport()) {
      report('曲の位置を移動するには音声エンジンへの接続が必要です。');
      return;
    }
    secondsEdited = false;
    const target = clamp(seconds, 0, length);
    if (seekTarget?.seconds === target) return;
    seekTarget = { seconds: target };
    updateAllMedia(true);
    void sendSeek();
  }

  function finishScrub(commit) {
    const target = scrubSeconds;
    scrubPointer = null;
    scrubSeconds = null;
    const moved = scrubDirty;
    scrubDirty = false;
    if (commit && moved) requestSeek(target);
    updateAllMedia(true);
  }

  on(scrub, 'pointerdown', event => {
    if (!event.isPrimary || event.button !== 0) return;
    scrubPointer = event.pointerId;
    scrubSeconds = scrub.valueAsNumber;
    scrubDirty = false;
    updateAllMedia();
  });
  on(win, 'pointerup', event => {
    if (event.pointerId === scrubPointer) win.setTimeout(() => {
      if (event.pointerId === scrubPointer) finishScrub(true);
    }, 0);
  });
  on(win, 'pointercancel', event => { if (event.pointerId === scrubPointer) finishScrub(false); });
  on(win, 'blur', () => { if (scrubPointer !== null) finishScrub(false); });
  on(scrub, 'input', () => {
    if (scrubPointer === null) return;
    scrubSeconds = scrub.valueAsNumber;
    scrubDirty = true;
    updateAllMedia();
  });
  on(scrub, 'change', () => {
    if (scrubPointer === null) requestSeek(scrub.valueAsNumber);
    else finishScrub(true);
  });
  on(secondsInput, 'input', () => { secondsEdited = true; });
  on(secondsInput, 'keydown', event => {
    if (event.key === 'Escape') {
      secondsEdited = false;
      secondsInput.value = String(millisecondSeconds(displayedSeconds()));
    }
  });
  listen('#film-locate', 'submit', event => {
    event.preventDefault();
    requestSeek(secondsInput.valueAsNumber);
  });
  listen('#film-mark', 'click', () => void run(async () => {
    const seconds = secondsInput.valueAsNumber;
    if (!finite(seconds) || seconds < 0 || seconds > length + 0.0005) {
      report('目印を置く位置を、曲の範囲内で秒指定してください。');
      return;
    }
    const names = new Set(markers.map(marker => marker.name));
    let index = 1;
    while (names.has(`目印 ${index}`)) index++;
    const name = `目印 ${index}`;
    await editMarker(null, { name, unit: 'seconds', value: Math.min(length, millisecondSeconds(seconds)) });
    secondsEdited = false;
    query('#film-marker-box').open = true;
    markerList.children[markers.findIndex(marker => marker.name === name)]?.querySelector('input').focus();
  }));

  on(playButton, 'click', () => {
    if (playPending) return;
    const epoch = generation;
    playPending = true;
    syncTransportControls();
    void run(async () => {
      try {
        if (clock.playing) await (host.pause ?? host.stop)();
        else await host.play();
      } finally {
        if (generation === epoch) {
          playPending = false;
          syncTransportControls();
        }
      }
    });
  });
  on(unlockButton, 'click', () => {
    for (const source of sources) if (source.blocked) source.blocked = false;
    updateAllMedia(true);
    if (!clock.playing) playButton.click();
  });

  for (const source of sources) {
    on(source.choose, 'click', () => source.file.click());
    on(source.eject, 'click', () => unlinkMedia(source));
    on(source.file, 'change', () => {
      if (source.file.files[0]) attachMedia(source, source.file.files[0]);
      source.file.value = '';
    });
    on(source.media, 'loadedmetadata', () => updateMedia(source, true));
    on(source.media, 'error', () => {
      if (!source.url || !source.media.error) return;
      showMediaError(source, `${source.label}を読み込めません。ブラウザで再生できる形式のファイルを選んでください。`);
      updateMedia(source);
    });
    on(source.mute, 'click', () => {
      settings[source.id].muted = !settings[source.id].muted;
      updateMediaControls(source);
      updateMedia(source);
    });
    on(source.level, 'input', () => {
      settings[source.id].volume = source.level.valueAsNumber / 100;
      updateMediaControls(source);
      updateMedia(source);
    });
    on(source.offset, 'change', () => {
      const seconds = source.offset.valueAsNumber;
      if (!finite(seconds) || !finite(milliseconds(seconds))) report('素材の遅れを秒で入力してください。');
      else settings[source.id].offset = millisecondSeconds(seconds);
      updateMediaControls(source);
      updateMedia(source, true);
    });
  }

  function changeLoop(next) {
    return host.edit('映像のループ範囲', project => { project.loop = { ...project.loop, ...next }; });
  }

  listen('#film-loop-capture-start', 'click', () => { startInput.value = String(millisecondSeconds(displayedSeconds())); });
  listen('#film-loop-capture-end', 'click', () => { endInput.value = String(millisecondSeconds(displayedSeconds())); });
  listen('#film-loop-off', 'click', () => void run(() => changeLoop({ enabled: false })));
  listen('#film-loop', 'submit', event => {
    event.preventDefault();
    const start = startInput.valueAsNumber;
    const end = Math.min(length, endInput.valueAsNumber);
    if (!finite(start) || !finite(end) || endInput.valueAsNumber > length + 0.0005 || start < 0 || end <= start) {
      report('ループの開始と終了を、曲の範囲内で順に指定してください。');
      return;
    }
    void run(() => changeLoop({ enabled: true, start: host.secToBeat(start), end: Math.min(host.project().lengthBeats, host.secToBeat(end)) }));
  });

  listen('#film-save-settings', 'click', () => {
    const file = new win.Blob([JSON.stringify(settings, null, 2) + '\n'], { type: 'application/json' });
    const link = doc.createElement('a');
    link.href = win.URL.createObjectURL(file);
    link.download = 'aya-sync.json';
    link.click();
    win.setTimeout(() => win.URL.revokeObjectURL(link.href), 1000);
  });
  listen('#film-open-settings', 'click', () => settingsFile.click());
  on(settingsFile, 'change', () => {
    const file = settingsFile.files[0];
    settingsFile.value = '';
    if (!file) return;
    const epoch = generation;
    const read = ++latestSettingsRead;
    void run(async () => {
      if (file.size > 1000000) throw new Error('同期設定のファイルが大きすぎます。');
      const text = await file.text();
      if (generation !== epoch || read !== latestSettingsRead) return;
      let data;
      try { data = JSON.parse(text); } catch { throw new Error('同期設定のJSONを読み込めません。'); }
      settings = decodeFilmSettings(data);
      sources.forEach(updateMediaControls);
      updateAllMedia(true);
    });
  });
  // Give the focused film controls their normal keyboard behavior in the studio.
  on(root, 'keydown', event => { if (!(event.ctrlKey || event.metaKey)) event.stopPropagation(); });
  on(doc, 'visibilitychange', () => {
    if (doc.hidden) sources.forEach(source => source.media.pause());
    else sources.forEach(source => { source.forceSeek = true; });
  });
  on(win, 'pagehide', () => sources.forEach(source => source.media.pause()));

  function reset() {
    generation++;
    settings = newSettings();
    clock = { seconds: 0, playing: false, time: win.performance.now() };
    seekTarget = null;
    scrubPointer = null;
    scrubSeconds = null;
    scrubDirty = false;
    secondsEdited = false;
    secondsInput.value = '0';
    playPending = false;
    sources.forEach(unlinkMedia);
    readProject();
    showMarkers();
    showScale();
    syncTransportControls();
  }

  sources.forEach(updateMediaControls);
  readProject();
  showMarkers();
  return { update, reset };
}
