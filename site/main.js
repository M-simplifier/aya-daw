'use strict';

// The browser plays files only. Aya rendered every preview offline.
(() => {
  const japanese = document.documentElement.lang === 'ja';
  const t = (ja,en) => japanese ? ja : en;
  const clock = seconds => Math.floor(seconds / 60) + ':' + String(Math.floor(seconds % 60)).padStart(2,'0');
  const players = new Map();
  const all = (root,selector) => Array.from(root.querySelectorAll(selector));
  const elapsed = seconds => {
    const min = Math.floor(seconds/60), sec = Math.floor(seconds%60);
    return t(`${min}分${sec}秒`,`${min} min ${sec} s`);
  };

  function syncDiagram(root) {
    if (root.closest('.recording')) {
      const points = all(document,'.position');
      const chords = all(document,'[data-chord]');
      let previous = -1;
      return time => {
        const entrance = Math.min(8,Math.floor(time / 2.6));
        if (entrance === previous) return;
        previous = entrance;
        const slot = (entrance * 13) % 8;
        points.forEach(p => p.classList.toggle('active',Number(p.dataset.slot) === slot));
        chords.forEach(p => p.classList.toggle('active',entrance<8 && Number(p.dataset.chord) === slot));
      };
    }
    const study = root.closest('[data-study]');
    if (!study) return () => {};
    const rows = all(study,'[data-row]');
    const seconds = Number(study.dataset.study) * 0.2;
    let previous = -1;
    return time => {
      if (time >= 14*1.6) time = 14*1.6-0.01; // Hold the final entrance through the tail.
      const active = Math.floor(time/seconds) % rows.length;
      if (active === previous) return;
      previous = active;
      rows.forEach((row,i) => row.classList.toggle('current',i===active));
    };
  }

  function enhance(root) {
    const audio = root.querySelector('audio');
    const transport = root.querySelector('.transport');
    const button = root.querySelector('.toggle');
    const range = root.querySelector('input');
    const counter = root.querySelector('.clock');
    const warning = root.querySelector('.warning');
    const diagram = syncDiagram(root);
    const update = () => {
      const now = audio.currentTime;
      diagram(now);
      if (!Number.isFinite(audio.duration) || !audio.duration) return;
      range.disabled = false;
      range.max = audio.duration;
      range.value = now;
      range.style.setProperty('--progress',(100*now/audio.duration)+'%');
      range.setAttribute('aria-valuetext',elapsed(now) + ' / ' + elapsed(audio.duration));
      counter.textContent = clock(now) + ' / ' + clock(audio.duration);
    };
    function status() {
      const playing = !audio.paused && !audio.ended;
      root.classList.toggle('playing',playing);
      button.setAttribute('aria-label',(playing?t('一時停止','Pause'):t('再生','Play')) + ' · ' + button.dataset.title);
    }
    function error() {
      warning.hidden = false;
      status();
    }
    function play(at) {
      for (const peer of players.values()) if (peer.audio !== audio) peer.audio.pause();
      warning.hidden = true;
      if (at !== undefined) audio.currentTime = at;
      else if (audio.ended) audio.currentTime = 0;
      audio.play().catch(e => {
        if (e.name !== 'AbortError') error();
      });
    }
    button.addEventListener('click',() => audio.paused ? play() : audio.pause());
    range.addEventListener('input',() => {
      audio.currentTime = Number(range.value);
      update();
    });
    for (const type of ['loadedmetadata','durationchange','timeupdate','seeked']) audio.addEventListener(type,update);
    for (const type of ['play','pause','ended']) audio.addEventListener(type,status);
    audio.addEventListener('error',error);
    players.set(root,{audio, play});
    audio.controls = false;
    transport.hidden = false;
    update();
    const cue = root.closest('.recording')?.querySelector('.cue');
    if (cue) {
      for (const jump of all(cue,'[data-jump]')) {
        jump.addEventListener('click',() => play(Number(jump.dataset.jump)));
      }
      cue.hidden = false;
    }
  }
  for (const root of all(document,'[data-player]')) enhance(root);
  for (const capture of all(document,'.capture')) {
    const views = all(capture,'[data-caption]');
    const image = capture.querySelector('img');
    for (const view of views) view.addEventListener('click',event => {
      if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      image.src = view.href;
      image.alt = view.dataset.caption;
      capture.querySelector('figcaption span').textContent = image.alt;
      for (const link of all(capture,'.full')) link.href = image.src;
      for (const link of views) link.setAttribute('aria-current', String(link === view));
    });
  }
  for (const cue of all(document,'.pair .cue')) {
    const takes = all(cue.parentElement,'[data-player]');
    for (const button of all(cue,'[data-take]')) {
      button.addEventListener('click',() => players.get(takes[Number(button.dataset.take)]).play(14.8));
    }
    cue.hidden = false;
  }

  for (const comparison of all(document,'[data-comparison]')) {
    const tabs = all(comparison,'[data-period]');
    const panels = all(comparison,'[data-study]');
    const status = comparison.querySelector('[role=status]');
    const selected = () => panels.find(panel => !panel.hidden);
    const player = panel => players.get(panel.querySelector('[data-player]'));
    panels.forEach(panel => { panel.hidden = panel.dataset.study !== '13'; });
    for (const tab of tabs) {
      tab.addEventListener('click',() => {
        const previous = selected();
        if (previous.dataset.study === tab.dataset.period) return;
        const restart = !player(previous).audio.paused;
        player(previous).audio.pause();
        panels.forEach(panel => { panel.hidden = panel.dataset.study !== tab.dataset.period; });
        tabs.forEach(button => button.setAttribute('aria-pressed', String(button===tab)));
        const target = selected();
        const next = player(target);
        if (restart) next.play(0);
        else if (next.audio.readyState) next.audio.currentTime = 0;
        status.textContent = target.querySelector('.insight').textContent;
      });
    }
    comparison.querySelector('.period').hidden = false;
  }
  document.addEventListener('keydown',e => {
    if (e.key === 'Escape') for (const player of players.values()) player.audio.pause();
  });
  if (navigator.clipboard?.writeText) for (const button of all(document,'.copy')) {
    const label = button.textContent;
    let timeout;
    button.hidden = false;
    button.addEventListener('click',async () => {
      const code = button.closest('.listing').querySelector('code');
      try {
        await navigator.clipboard.writeText(code.textContent);
        button.textContent = t('コピーしました','Copied');
      } catch {
        const range = document.createRange();
        range.selectNodeContents(code);
        const selection = window.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
        button.textContent = t('選択しました','Selected');
      }
      clearTimeout(timeout);
      timeout = setTimeout(() => { button.textContent = label; },1800);
    });
  }
})();
