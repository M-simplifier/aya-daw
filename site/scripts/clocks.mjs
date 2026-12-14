import { strict as assert } from 'node:assert';
import { sample, read } from './media.mjs';

// Turn the release example into a compact set of *read heads*. The score
// asks when to play each note. The dial asks the opposite question.
export function readHeads() {
  const score = JSON.parse(sample('orbit.score.json'));
  const {parts} = JSON.parse(sample('orbit.weave.json'));
  assert.equal(score.tempo,120);
  assert.ok(score.bars>=22);
  assert.equal(score.beatsPerBar,4);
  assert.ok(!score.conductor?.tempos?.length && !score.conductor?.anchors?.length);
  const sections = [];
  for (let i=0;i<score.clips.length;i+=2) {
    const left = score.clips[i], right = score.clips[i+1];
    assert.equal(left.pattern,right.pattern);
    assert.equal(left.at,right.at);
    assert.equal(left.track,'west');
    assert.equal(right.track,'east');
    const length = score.patterns.find(p=>p.id===left.pattern).length;
    const part = index=>parts.find(p=>p.clips.includes('score.clip.'+(index+1)));
    const period = part(i)?.period ?? length;
    const head = index=>{
      const p = part(index);
      if (!p) return [];
      assert.equal(p.period,period);
      // Invert a composition by reversing its order and swapping coordinates.
      const steps = p.inverse ? p.clocks : [...p.clocks].reverse();
      return steps.map(step=>[[0,0],...step.map(([a,b])=>p.inverse?[a,b]:[b,a]),[period,period]]);
    };
    assert.equal(length%period,0);
    sections.push({at:left.at,length,period,heads:[head(i),head(i+1)]});
  }
  assert.deepEqual(sections.map(s=>[s.at,s.length,s.period]),[[0,16,16],[16,32,32],[48,32,16],[80,8,8]]);
  assert.ok(score.patterns.find(p=>p.id===score.clips[2].pattern).notes.some(([at,,pitch])=>at===16 && pitch===65));
  return sections;
}

const repeat = (n,f)=>Array.from({length:n},(_,i)=>f(i)).join('');

// Project both parts onto one horizontal performance timeline. Each mark
// extends between two independently mapped beats, just like a held note.
export function pianoRoll({t,root,track}) {
  const score = JSON.parse(sample('orbit.score.json')), sections = readHeads();
  const x = time => +(38+time*15).toFixed(2);
  const y = (side,pitch)=> 134+side*131-(pitch-50)*2.4;
  const map = (v,points)=>{
    const i=points.findIndex(([,b])=>b>=v);
    if(i===0) return 0;
    const [a,b]=points[i-1], [c,d]=points[i];
    return a+(c-a)*(v-b)/(d-b);
  };
  const voices = repeat(2,side=>{
    let labels='';
    const bars = sections.map(({at,period,heads},i)=>{
      const clip=score.clips[i*2+side];
      const {notes}=score.patterns.find(p=>p.id===clip.pattern);
      const clocks=[...heads[side]].reverse();
      const seconds=beat=>{
        const local=beat%period;
        return (at + beat-local + clocks.reduce(map,local))/2;
      };
      const strokes = notes.map(([start,length,pitch])=>{
        const when=seconds(start), h=y(side,pitch).toFixed(1);
        if(i===1 && start===16 && pitch===65) {
          assert.ok(Math.abs(when-(side?52/3:14.5))<1e-7);
          const pos=x(when);
          labels=`<g fill="currentColor">
            <path d="M${pos} ${h}V${side?277:31}" stroke="currentColor" stroke-width="2"/>
            <circle cx="${pos}" cy="${h}" r="8" stroke="#101729" stroke-width="2"/>
            <text x="${pos}" y="${side?300:23}" text-anchor="middle">F · ${when.toFixed(2)} s</text>
          </g>`;
        }
        return `M${x(when)} ${h}H${x(seconds(start+length))}`;
      }).join('');
      return `<path d="${strokes}" stroke="currentColor" stroke-width="4" opacity=".85"/>`;
    }).join('');
    return `<g color="${side?'#ffbd77':'#90e2f8'}"><text fill="currentColor" x="0" y="${95+side*131}">${side?'R':'L'}</text>${bars}${labels}</g>`;
  });
  return `<div class="proof">
    <svg viewBox="0 0 760 314" aria-hidden="true">
      <g stroke="#ffffff38">${[0,8,24,32,40,44].map(t=>`<path d="M${x(t)} 42V266"/>`).join('')}</g>
      ${voices}
      <path class="needle" d="M38 40V267" stroke="#ecffb8" stroke-width="2.5"/>
    </svg>
    ${track(t,'orbit',root,t('二つの時計、一つの星','Two Clocks, One Star'))}
    <div class="cue" hidden>
      <button type="button" data-jump="13.8"><span>0:13.8</span> ${t('左のファの直前','Before the first F')}</button>
      <button type="button" data-jump="22"><span>0:22</span> ${t('再会の直前','Before they meet')}</button>
    </div>
  </div>`;
}

function face(side) {
  const left = side==='L', color = left?'#90e2f8':'#ffbd77';
  const petals = repeat(48,i => {
    const angle=(i*360/48).toFixed(3);
    return `<ellipse rx="152" ry="${(102+15*Math.sin(i*Math.PI/12)).toFixed(2)}" transform="rotate(${angle})"/>`;
  });
  const ticks=repeat(64,i=>`<path d="M0 -167V${i%4===0?-180:-171}" transform="rotate(${i*5.625})" opacity="${i%4===0?1:.45}"/>`);
  const start=left?1:-1;
  return `<g transform="translate(${left?198:502} 209)" color="${color}" data-dial="${side}">
    <circle r="190" fill="url(#glow-${side})"/>
    <g fill="none" stroke="currentColor">
      <g stroke-width=".7" stroke-opacity=".44">${petals}</g>
      <circle r="152" stroke-width="1.4" stroke-opacity=".7"/>
      <circle r="160" stroke-opacity=".28"/>
      <g stroke-width="1.2">${ticks}</g>
    </g>
    <g class="hand">
      <path d="M${start*84} 0 H${start*152}" stroke="currentColor" stroke-width="2"/>
      <circle cx="${start*152}" r="16" fill="currentColor" opacity=".25"/>
      <circle cx="${start*152}" r="7.5" fill="currentColor" stroke="#111625" stroke-width="2"/>
    </g>
    <g fill="currentColor" text-anchor="middle">
      <text y="-32" font-size="21">${side}</text>
      <text class="count" y="16" font-size="39">0.00</text>
      <text y="47" font-size="14" letter-spacing="3">BEAT</text>
    </g>
  </g>`;
}

function dials() {
  return `<svg aria-hidden="true" class="dials" viewBox="0 0 700 418">
    <defs>
      <radialGradient id="glow-R"><stop stop-color="#ffbf70" stop-opacity="0"/><stop offset=".77" stop-color="#ffb464" stop-opacity=".13"/><stop offset="1" stop-color="#ffae57" stop-opacity="0"/></radialGradient>
      <radialGradient id="glow-L"><stop stop-color="#73dcff" stop-opacity="0"/><stop offset=".77" stop-color="#89e5f8" stop-opacity=".14"/><stop offset="1" stop-color="#9aedff" stop-opacity="0"/></radialGradient>
      <radialGradient id="flash"><stop stop-color="white"/><stop offset=".25" stop-color="#fff3d6" stop-opacity=".35"/><stop offset="1" stop-color="#ffe5be" stop-opacity="0"/></radialGradient>
    </defs>
    ${face('L')}${face('R')}
    <g class="conjunction" transform="translate(350 209)">
      <circle r="75" fill="url(#flash)"/>
      <path d="M0 -48 Q2 -3 32 0 Q2 3 0 48 Q-2 3 -32 0 Q-2 -3 0 -48" fill="#fffce7"/>
    </g>
  </svg>`;
}

function scoreFiles(t,assets) {
  return `<div class="files">
    <a href="${assets}orbit.score.json" download>${t('ピアノの譜面','Piano score')} ↓</a>
    <a href="${assets}orbit.weave.json" download>${t('時計の設定','Clock settings')} ↓</a>
  </div>`;
}

export function clocks({t,version,root,assets,dev,track}) {
  const info=JSON.stringify(readHeads()).replaceAll('"','&quot;');
  return `<section class="cover orbit" id="listen" aria-labelledby="headline" data-orbit="${info}">
    <div class="wrap twin">
      <div class="story">
        <p class="tag">${t('Windows用のオープンソースDAW','Open-source music studio for Windows')} <span>/</span> v${version}</p>
        <h1 id="headline">${t('二つの時計、<br>一つの星。','Two Clocks,<br>One Star.')}</h1>
        <p class="lead">${t('左右のピアノが同じ譜面を弾きます。<span>8秒後、</span>左は先へ、右はゆっくり。二人が同じ音に戻る瞬間を聴き取れますか。','Two pianists share a score. Eight seconds in, the left piano races ahead. The right lingers. Can you hear them meet again?')}</p>
        <a class="link-to-score" href="#prism">${t('新曲「Prism」で編成の変化を聴く','New · Hear the shifting mix in Prism')} ↓</a>
      </div>
      <figure class="orbits">
        ${dials()}
        <figcaption>${t('数字は譜面の拍。針が出会うと星が光ります。','The dials count beats in the score. Watch the star when the hands meet.')}</figcaption>
      </figure>
      <div class="deck">
        <div class="switch" role="group" aria-label="${t('二つの演奏を比較','Compare performances')}" hidden>
          <button type="button" data-mode="orbit" aria-pressed="true">${t('別々の時計','Two clocks')}</button>
          <button type="button" data-mode="straight" aria-pressed="false">${t('同じ時計','One clock')}</button>
        </div>
        <div data-performance="orbit"><noscript>${t('別々の時計','Two clocks')}</noscript>${track(t,'orbit',root,t('ピアノ二重奏 · 別々の時計','Piano duet · Two clocks'))}</div>
        <div data-performance="straight"><noscript>${t('同じ時計','One clock')}</noscript>${track(t,'straight',root,t('ピアノ二重奏 · 同じ時計','Piano duet · One clock'))}</div>
        <div class="cue" hidden>
          <button type="button" data-seek="8"><span>0:08</span> ${t('分かれる','Part')}</button>
          <button type="button" data-seek="22"><span>0:22</span> ${t('再会の直前','Almost together')}</button>
          <button type="button" data-seek="38"><span>0:38</span> ${t('最後の和音へ','Final chord')}</button>
        </div>
      </div>
      <div class="notes">
        <p>${t('演奏中に時計を切り替えると、同じ箇所で二人の息の合わせ方を聴き比べられます。','Switch clocks while listening to compare the two performances at the same point in the piece.')}</p>
        ${scoreFiles(t,assets)}
        <a class="link-to-score" href="${dev}#weave">${t('Ayaで二人の時計を作る','Build the clocks in Aya')} →</a>
      </div>
    </div>
  </section>`;
}

export function tide({t,root,assets,dev,track}) {
  const peaks = JSON.parse(read('media-sources.json')).music['second-swell'].peaks;
  const lines=peaks.map((value,i)=>`M${i*5+2.5} ${105-value}V${105+value}`).join('');
  return `<section class="tide wrap" id="swell" aria-labelledby="swell-title">
    <div class="note">
      <p class="tag">12 s <span>/</span> Second Swell</p>
      <h2 id="swell-title">${t('波が、息をする。','A wave draws breath.')}</h2>
      <p>${t('二度目の波が引くところで、誰かが息を吸ったように聞こえませんか。やがて、かすかな「レ」が残ります。水音も息遣いも、Ayaの中でHaskellのコードが作り出しています。','As the second wave recedes, listen for something like an intake of breath. A faint D hangs in the air. Aya synthesized the water, the breath and the note in Haskell.')}</p>
      <div class="files"><a href="${assets}second-swell.json" download>${t('波の譜面','Sound score')} ↓</a><a href="${dev}#field">${t('仕組みを読む','See the synthesis')} →</a></div>
    </div>
    <div class="shore">
      <svg viewBox="0 0 600 210" aria-hidden="true">
        <defs><clipPath id="played"><rect width="0" height="210"/></clipPath></defs>
        <g stroke="#8eaabd"><path id="water" d="${lines}" fill="none" stroke-width="3.6"/></g>
        <use href="#water" stroke-width="3.6" clip-path="url(#played)" class="water-progress"/>
      </svg>
      <div class="sound-times" aria-hidden="true"><span>0:00</span><span>0:06</span><span>0:12</span></div>
      ${track(t,'second-swell',root,'Second Swell')}
    </div>
  </section>`;
}
