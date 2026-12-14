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
    const prism = root.closest('.prism');
    if (prism) {
      const route = JSON.parse(prism.querySelector('[data-blend]').dataset.blend);
      const cursor = prism.querySelector('[data-cursor]');
      const labels = all(prism,'.shares b');
      const repeat = prism.querySelector('[data-repeat]');
      const audio = root.querySelector('audio');
      repeat.hidden = false;
      repeat.addEventListener('click',() => {
        audio.loop = !audio.loop;
        repeat.setAttribute('aria-pressed',String(audio.loop));
      });
      prism.querySelector('.shares').hidden = false;
      return time => {
        const i = route.findIndex(point=>point[0]>time);
        const k = i<0 ? route.length-1 : Math.max(1,i);
        const a = route[k-1], b = route[k];
        const u = Math.min(1,Math.max(0,(time-a[0])/(b[0]-a[0])));
        const at = n => a[n]+u*(b[n]-a[n]);
        cursor.setAttribute('transform','translate('+at(1)+' '+at(2)+')');
        // Round cumulative boundaries so the printed percentages sum to 100.
        let total = 0;
        labels.forEach((label,index)=>{
          const previous = Math.round(total);
          total += at(3+index);
          const value = (Math.round(total)-previous)+'%';
          if (label.textContent !== value) label.textContent = value;
        });
      };
    }
    const proof = root.closest('.proof');
    if (proof) {
      const needle = proof.querySelector('.needle');
      return time => needle.setAttribute('transform','translate('+Math.min(time,48)*15+' 0)');
    }
    const water = root.closest('.shore');
    if (water) {
      const progress = water.querySelector('#played rect');
      return time => progress.setAttribute('width',Math.min(600,time*50));
    }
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
    if (root.closest('.proof,.prism') && !matchMedia('(prefers-reduced-motion: reduce)').matches) {
      let frame;
      function animate() {
        diagram(audio.currentTime);
        if (!audio.paused) frame=requestAnimationFrame(animate);
      }
      audio.addEventListener('playing',()=>{ cancelAnimationFrame(frame); animate(); });
    }
    for (const type of ['play','pause','ended']) audio.addEventListener(type,status);
    audio.addEventListener('error',error);
    players.set(root,{audio, play, update});
    audio.controls = false;
    transport.hidden = false;
    update();
    const cue = root.closest('.recording,.proof')?.querySelector('.cue');
    if (cue) {
      for (const jump of all(cue,'[data-jump]')) {
        jump.addEventListener('click',() => play(Number(jump.dataset.jump)));
      }
      cue.hidden = false;
    }
  }
  for (const root of all(document,'[data-player]')) enhance(root);

  // Evaluate the inverse clock: for a performed beat, what beat of the
  // original score is the player reading? The stored maps are in read order.
  function atPoint(value, knots) {
    const index = knots.findIndex(([x])=>x>=value);
    if (index===0) return knots[0][1];
    if (index<0) return knots.at(-1)[1];
    const [x,y]=knots[index-1], [u,v]=knots[index];
    return y + (value-x)*(v-y)/(u-x);
  }

  for (const stage of all(document,'[data-orbit]')) {
    const sections = JSON.parse(stage.dataset.orbit);
    const scoreEnd = sections.at(-1).at + sections.at(-1).length;
    const panels = all(stage,'[data-performance]');
    const buttons = all(stage,'[data-mode]');
    const dials = all(stage,'[data-dial]').map(dial=>({
      hand:dial.querySelector('.hand'), count:dial.querySelector('.count')
    }));
    const glow=stage.querySelector('.conjunction');
    const quieter = matchMedia('(prefers-reduced-motion: reduce)');
    const performer = panel => players.get(panel.querySelector('[data-player]'));
    let selected=panels[0], animation;
    function draw(describe=false) {
      const {currentTime:time,duration} = performer(selected).audio;
      const beat = Math.min(scoreEnd,time*2);
      const section = sections.find(s=>beat < s.at+s.length) ?? sections.at(-1);
      const local = (beat-section.at) % section.period;
      let distance = 0;
      for (const [index,{hand,count}] of dials.entries()) {
        const steps = selected.dataset.performance==='orbit' ? section.heads[index] : [];
        const cursor = steps.reduce(atPoint,local);
        const written = beat-local+cursor;
        const phase=cursor/section.period;
        distance=Math.max(distance,Math.min(phase,1-phase));
        hand.setAttribute('transform','rotate('+(index?-360:360)*phase+')');
        const label=written.toFixed(2);
        if (count.textContent!==label) count.textContent=label;
      }
      glow.style.opacity=Math.max(0,1-distance*24);
      if (describe && Number.isFinite(duration)) {
        const [l,r]=dials.map(dial=>dial.count.textContent);
        const reading=t(`左 ${l}拍、右 ${r}拍`,`left beat ${l}, right beat ${r}`);
        selected.querySelector('input').setAttribute('aria-valuetext',elapsed(time)+' / '+elapsed(duration)+', '+reading);
      }
    }
    function tick() {
      draw();
      if (!performer(selected).audio.paused && !quieter.matches)
        animation=requestAnimationFrame(tick);
    }
    for (const panel of panels) {
      panel.hidden = panel!==selected;
      const {audio} = performer(panel);
      panel.querySelector('input').addEventListener('input',()=>draw(true));
      for (const name of ['loadedmetadata','durationchange','timeupdate','seeked','pause','ended']) {
        audio.addEventListener(name,() => { if(panel===selected) draw(true); });
      }
      audio.addEventListener('playing',() => {
        if (panel!==selected) return;
        cancelAnimationFrame(animation);
        tick();
      });
    }
    for (const button of buttons) button.addEventListener('click',()=>{
      const next = panels.find(panel=>panel.dataset.performance===button.dataset.mode);
      if (selected===next) return;
      const old = performer(selected).audio;
      const when = old.ended ? 0 : old.currentTime;
      const running = !old.paused;
      old.pause();
      cancelAnimationFrame(animation);
      selected = next;
      for (const panel of panels) panel.hidden = panel!==selected;
      for (const item of buttons) item.setAttribute('aria-pressed',String(item===button));
      const active = performer(selected);
      if (running) active.play(when);
      else {
        active.audio.currentTime = when;
        if (when && !active.audio.readyState) active.audio.preload='metadata';
        active.update();
      }
      draw(true);
    });
    for (const jump of all(stage,'[data-seek]')) jump.addEventListener('click',()=>{
      performer(selected).play(Number(jump.dataset.seek));
    });
    stage.querySelector('.switch').hidden=false;
    stage.querySelector('.cue').hidden=false;
    draw();
  }
  for (const capture of all(document,'.capture')) {
    const views = all(capture,'[data-caption]');
    const image = capture.querySelector('img');
    for (const view of views) view.addEventListener('click',event => {
      if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      image.src = view.href;
      image.alt = view.dataset.caption;
      capture.querySelector('.description').textContent = image.alt;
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
