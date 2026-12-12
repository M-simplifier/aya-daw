import {clamp} from './model.js';
import {api} from './api.js';
import {withBeats,gridBeat,limitBeat,readBeat,beatAt,compareBeat,decimal} from './beats.js';

const esc = value => String(value ?? '').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
export const color = value => /^#[0-9a-f]{6}$/i.test(value) ? value : '#7cc4c3';

export function drawOverview(canvas, project) {
  const {clientWidth:w,clientHeight:h} = canvas;
  if (!w||!h) return;
  const ctx = canvas.getContext('2d'), scale = devicePixelRatio || 1;
  canvas.width = Math.round(w*scale);
  canvas.height = Math.round(h*scale);
  ctx.scale(scale,scale);
  const row = h/Math.max(1,project.tracks.length);
  const tracks = new Map(project.tracks.map((t,i)=>[t.id,{t,i}]));
  for (const clip of project.clips) {
    const {t,i} = tracks.get(clip.trackId);
    ctx.fillStyle = color(t.color);
    ctx.globalAlpha = t.mute ? .32 : .85;
    ctx.fillRect(w*clip.start/project.lengthBeats,row*i,Math.max(.8,w*clip.length/project.lengthBeats-.8),Math.max(1,row-.75));
  }
}

// Draw the compiled performance, including exceptions to a shared pattern.
// A canvas per visible clip avoids a DOM element for every resolved note.
export function drawClips(lanes, clips, notes, origins) {
  const groups = new Map();
  for (const n of notes) {
    if (!groups.has(n.clipId)) groups.set(n.clipId,[]);
    groups.get(n.clipId).push(n);
  }
  const byId = new Map(clips.map(c=>[c.id,c]));
  const originalStart = new Map(origins?.map(c=>[c.id,c.start]));
  for (const canvas of lanes.querySelectorAll('.clip-pitches')) {
    const el = canvas.parentElement, clip = byId.get(el.dataset.clip);
    const ns = groups.get(clip.id);
    if (!ns?.length) continue;
    const ctx = canvas.getContext('2d');
    canvas.width = clamp(Math.round(parseFloat(el.style.width)*2),12,1800);
    canvas.height = 52;
    const [lo,hi] = ns.reduce(([lo,hi],n)=>[Math.min(lo,n.pitch),Math.max(hi,n.pitch)],[Infinity,-Infinity]);
    const step = 39/Math.max(8,hi-lo);
    const width = canvas.width/clip.length;
    ctx.fillStyle = el.style.getPropertyValue('--clip-color');
    for (const n of ns) {
      ctx.globalAlpha = clamp(.45+.64*n.velocity,.45,1);
      ctx.fillRect((n.start-(originalStart.get(clip.id)??clip.start))*width,23+(0.5*(hi+lo)-n.pitch)*step,Math.max(2,n.duration*width-1),5);
    }
  }
}

export function selectRange(from,to,quantum,length) {
  const fit = n => limitBeat(gridBeat(n,quantum||.000001),0,length);
  const start = fit(Math.min(from,to)), end = fit(Math.max(from,to));
  const result=withBeats({},{start,end});
  return result.end>result.start ? result : null;
}

export function exportForm(project, range) {
  const target=range??project.loop;
  const start=beatAt(target,'start'),end=beatAt(target,'end');
  const choose=(kind,rows)=>rows.map(r=>`<label><input type="checkbox" data-export-kind="${kind}" value="${esc(r.id)}">${kind==='bus'?'BUS · ':''}${esc(r.name??r.id)}</label>`).join('');
  return `<div class="field-row">
    <label class="field"><span>書き出す区間</span><select id="export-mode">
      <option value="project">全曲と余韻</option><option value="range">区間を指定</option>
      <option value="loop">繰り返し用に余韻を折り返す</option>
    </select></label>
    <label class="field"><span>WAV · ステレオ 48 kHz</span><select id="export-format">
      <option value="pcm24">24 bit PCM</option><option value="pcm16">16 bit PCM</option>
      <option value="float32">32 bit float</option>
    </select></label></div>
    <div id="export-fields" hidden>
      <div class="field-row">
        <label class="field"><span>単位</span><select id="export-unit"><option value="beats">拍</option><option value="seconds">秒</option><option value="frames">フレーム</option></select></label>
        <label class="field"><span>開始（曲頭が0）</span><input id="export-start" type="text" value="${esc(start)}"></label>
        <label class="field"><span>終了（含まない）</span><input id="export-end" type="text" value="${esc(end)}"></label>
      </div>
      <div class="field-row" id="export-context">
        <label class="field"><span>前に残すフレーム数</span><input type="number" min="0" id="export-before" value="0"></label>
        <label class="field"><span>後に残すフレーム数</span><input type="number" min="0" id="export-after" value="0"></label></div>
      <div class="field-row" id="export-fold" hidden>
        <label class="field"><span>折り返すフレーム数</span><input type="number" min="0" id="export-tail" placeholder="自動"></label>
        <label class="field"><span>フェードのフレーム数</span><input type="number" min="0" id="export-fade" placeholder="自動"></label></div>
    </div>
    <p>全体のミックスに加えて、個別に保存するパートを選べます。</p>
    <label class="confirmation-text"><input id="export-stems" type="checkbox"> 全トラック</label>
    ${project.mixer?.buses?.length?'<label class="confirmation-text"><input id="export-buses" type="checkbox"> 全バス</label>':''}
    <details class="stem-picker"><summary>必要なパートだけを選ぶ</summary>
      <div>${choose('track',project.tracks)}${choose('bus',project.mixer?.buses??[])}</div>
    </details>`;
}

export function readExport(form) {
  const get = id=>form.querySelector('#export-'+id);
  const mode = get('mode').value,format = get('format').value;
  const targets = [{kind:'master'}];
  if (get('stems').checked) targets.push({kind:'tracks'});
  if (get('buses')?.checked) targets.push({kind:'buses'});
  for (const field of form.querySelectorAll('[data-export-kind]:checked')) {
    const kind=field.dataset.exportKind;
    if (!targets.some(t=>t.kind===kind+'s')) targets.push({kind,id:field.value});
  }
  const request = {mode,format,targets};
  if (mode!=='project') {
    const start=readBeat(get('start').value), end=readBeat(get('end').value);
    if (compareBeat(start,end)>=0) throw new Error('書き出す範囲の開始と終了を確認してください');
    if(get('unit').value==='frames'&&(!Number.isSafeInteger(start)||!Number.isSafeInteger(end)))throw new Error('フレーム番号は整数で指定してください');
    request.range = {unit:get('unit').value,start,end};
    if (mode==='range') request.context = {beforeFrames:get('before').valueAsNumber,afterFrames:get('after').valueAsNumber};
    else {
      const tail = get('tail'),fade = get('fade');
      if (tail.value || fade.value) request.loopTail = {
        ...(tail.value?{frames:tail.valueAsNumber}:{}),...(fade.value?{fadeFrames:fade.valueAsNumber}:{})};
    }
  }
  return request;
}

export function exportSummary(result) {
  const files=result.manifest?.files??[];
  const frames=files[0]?.frames, count=files.filter(f=>f.clippedSamples>0 || f.overFullScaleSamples>0).length;
  const peak=level=>level>0?`${(20*Math.log10(level)).toFixed(2)} dBFS`:'−∞ dBFS';
  return `<p class="dialog-eyebrow">EXPORT COMPLETE</p><h2>音源ができました</h2>
    <p>${frames?`${clockDuration(frames)} · ${frames.toLocaleString('ja-JP')}フレーム · `:''}保存するファイルを選んでください。</p>
    ${count?`<p class="text-danger">${count}ファイルで振幅が上限を超えました。音量やリミッターを確認してください。</p>`:''}
    <ul class="download-list">${result.files.map(item=>{
      const stats=files.find(f=>f.name===item.name);
      return `<li><a href="${esc(item.url)}" download="${esc(item.name)}">↓　${esc(item.name)}
        ${stats?`<span>${esc(stats.label)} · ${peak(stats.samplePeak)} · クリップ ${stats.clippedSamples}</span>`:'<span>目印や区間の記録</span>'}</a></li>`;
    }).join('')}</ul><div class="dialog-actions"><button class="accent" data-action="close-modal">完了</button></div>`;
}

function clockDuration(frames) { return `${Number((frames/48000).toFixed(5))}秒`; }

export function configureExport(form,map) {
  const unit = form.querySelector('#export-unit'), mode = form.querySelector('#export-mode');
  let previous = unit.value;
  mode.onchange = ()=>{
    form.querySelector('#export-fields').hidden = mode.value==='project';
    form.querySelector('#export-context').hidden = mode.value!=='range';
    form.querySelector('#export-fold').hidden = mode.value!=='loop';
  };
  unit.onchange = ()=>{
    for (const field of ['start','end']) {
      const input = form.querySelector('#export-'+field), v=decimal(input.value);
      if(!Number.isFinite(v))continue;
      const s = previous==='beats'?map.beatToSec(v):previous==='frames'?v/48000:v;
      input.value = unit.value==='beats'?Number(map.secToBeat(s).toFixed(8)):unit.value==='frames'?Math.round(s*48000):Number(s.toFixed(9));
    }
    previous = unit.value;
  };
  for (const kind of ['track','bus']) {
    const all=form.querySelector(kind==='track'?'#export-stems':'#export-buses');
    if (all) all.onchange = ()=>{
      for (const field of form.querySelectorAll(`[data-export-kind="${kind}"]`)) field.disabled=all.checked;
    };
  }
}

export function openPerformance(dialog, host) {
  const project = host.project();
  if (!project.tracks.length || !project.patterns.length) throw new Error('音型をひとつ作ってからイベントを追加してください');
  const options = (rows,id) => rows.map(r=>`<option value="${esc(r.id)}" ${r.id===id?'selected':''}>${esc(r.name)}</option>`).join('');
  dialog.innerHTML = `<p class="dialog-eyebrow">EVENTS</p><h2>出来事に合わせて演奏する</h2>
    <p>足音やカットの時刻を並べて、選んだ音型を鳴らします。演奏は新しいトラックに追加されます。</p>
    <div class="field-row">
      <label class="field"><span>音色を借りるトラック</span><select id="event-track">${options(project.tracks,host.trackId)}</select></label>
      <label class="field"><span>音型</span><select id="event-pattern">${options(project.patterns,host.patternId)}</select></label>
      <label class="field"><span>鳴らし方</span><select id="event-pick"><option value="">音型全体</option><option value="cycle">順番に一音群ずつ</option><option value="value">強さで音群を選ぶ</option></select></label>
    </div>
    <div id="event-list"></div>
    <div class="take-buttons"><button id="new-event">＋ 出来事</button><button id="events-cues">目印を使う</button></div>
    <details id="event-advanced"><summary>CLIと共通の規則やイベントを直接書く</summary>
      <p>開いている間は、下のJSONを優先します。閉じると上の入力に戻ります。</p>
      <label>規則<textarea id="event-rules" rows="4"></textarea></label>
      <label>イベント<textarea id="event-input" rows="4"></textarea></label>
    </details>
    <div id="event-result" role="status"></div>
    <div class="dialog-actions"><button id="cancel-events">閉じる</button><button id="preview-events">作る音を確認</button>
      <button class="accent" id="apply-events" disabled>演奏を追加</button></div>`;
  const $ = s=>dialog.querySelector(s);
  let compiled, pending = false, lastInputs;
  function reset() {
    compiled = null;
    $('#apply-events').disabled = true;
    $('#event-result').textContent = '';
  }
  function row(unit,value,pan=0) {
    reset();
    $('#event-list').insertAdjacentHTML('beforeend',`<div class="event-row">
      <label>鳴らす位置<input name="time" type="text" value="${esc(value)}"></label>
      <select name="unit" aria-label="時刻の単位">${[['beat','拍'],['second','秒'],['frame','フレーム'],['marker','目印名']].map(([id,label])=>`<option value="${id}" ${unit===id?'selected':''}>${label}</option>`).join('')}</select>
      <label>強さ<input name="value" type="number" min="0" max="1" step=".01" value="1"></label>
      <label>定位<input name="pan" type="number" min="-1" max="1" step=".1" value="${pan}"></label>
      <select name="kind" aria-label="イベントの役割"><option value="cue">音を鳴らす</option><option value="end">全曲を止める</option></select>
      <button aria-label="出来事を削除">×</button></div>`);
    const element = $('#event-list').lastElementChild;
    element.querySelector('button').onclick = ()=>{element.remove();reset();};
  }
  function basic() {
    const events = [...dialog.querySelectorAll('.event-row')].map(el=>{
      const get = key=>el.querySelector(`[name="${key}"]`).value;
      const unit = get('unit'), time = get('time').trim();
      return {name:get('kind'),[unit]:unit==='marker'||time.includes('/')?time:Number(time),value:Number(get('value')),pan:Number(get('pan'))};
    });
    const pick = $('#event-pick').value;
    const rule = {id:'cue',on:'cue',track:$('#event-track').value,pattern:$('#event-pattern').value,gain:[.25,1],...(pick?{pick}:{})};
    return {rules:{version:1,rules:[rule],...(events.some(e=>e.name==='end')?{silenceOn:'end'}:{})},events:{version:1,events}};
  }
  function read() {
    return $('#event-advanced').open
      ? {rules:JSON.parse($('#event-rules').value),events:JSON.parse($('#event-input').value)} : basic();
  }
  dialog.oninput = reset;
  $('#new-event').onclick = ()=>row('beat',Number(host.beat().toFixed(6)));
  $('#events-cues').disabled = !host.markers.length;
  $('#events-cues').onclick = ()=>{
    $('#event-list').replaceChildren();
    host.markers.forEach(m=>row('marker',m.name));
  };
  $('#event-advanced').ontoggle = ()=>{
    reset();
    if (!$('#event-advanced').open) return;
    const data = basic();
    $('#event-rules').value = JSON.stringify(data.rules,null,2);
    $('#event-input').value = JSON.stringify(data.events,null,2);
  };
  $('#cancel-events').onclick = ()=>dialog.close();
  $('#preview-events').onclick = async()=>{
    if (pending) return;
    reset();
    try {
      pending = true;
      lastInputs = read();
      const result = await api('perform',{project,...lastInputs});
      if (JSON.stringify(read())!==JSON.stringify(lastInputs)) return;
      compiled = result;
      const {notes,events,silenceFrame} = result.report;
      $('#event-result').textContent = `出来事 ${events.length}件 · ${notes.length}音 · 追加トラック ${compiled.project.tracks.length-project.tracks.length}本${silenceFrame==null?'':` · ${silenceFrame}フレームで停止`}`;
      $('#apply-events').disabled = false;
    } catch (error) { $('#event-result').textContent = error.message; }
    finally { pending = false; }
  };
  $('#apply-events').onclick = ()=>{
    if (compiled && project===host.project() && JSON.stringify(read())===JSON.stringify(lastInputs)) {
      host.accept(compiled);
      dialog.close();
    }
  };
  row('beat',Number(host.beat().toFixed(6)));
  dialog.showModal();
}
