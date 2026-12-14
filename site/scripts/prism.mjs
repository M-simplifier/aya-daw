import { read } from './media.mjs';

// A position inside the triangle gives one set of mix gains. The time
// coordinate comes from the WAV clock, even for repeated waypoints.
export function prism({t,root,version,dev,track,source}) {
  const {sampleRate,points} = JSON.parse(read('media-sources.json')).prism;
  const vertices = [
    ['felt',92,280,'#ffc979',t('ピアノ','Piano')],
    ['pulse',288,52,'#9cebd5',t('＋リズム','+ Rhythm')],
    ['master',484,280,'#bba8ff',t('全奏','Full mix')]
  ];
  const route = points.map(({offsetFrame,state})=>{
    const mix = typeof state === 'string' ? {[state]:100} : state;
    const shares = vertices.map(([id])=>mix[id] ?? 0);
    const axis = n => vertices.reduce((sum,v,i)=>sum+v[n]*shares[i],0)/100;
    return [offsetFrame/sampleRate,axis(1),axis(2),...shares];
  });
  const labels = vertices.map(([id,x,y,color,label],i)=>`
    <circle cx="${x}" cy="${y}" r="8" fill="${color}"/>
    <text x="${x}" y="${i===1?23:321}" text-anchor="middle" fill="${color}">${label}</text>`).join('');
  return `<section id="prism" class="prism" aria-labelledby="prism-title">
    <div class="wrap prism-grid">
      <div>
        <p class="tag">Aya ${version} <span>/</span> Prism</p>
        <h2 id="prism-title">${t('ピアノを残して、<br>景色を変える。','Keep the piano.<br>Change the scene.')}</h2>
        <p class="lead">${t('ピアノに低音とドラムが加わり、8秒でガラスの音が高く跳ねます。16秒でまた最初の一音へ。ゲームで歩く場所に合わせて、この三つの編成を自由に混ぜられます。','Bass and drums join the piano. Eight seconds in, glass rings above it. At sixteen seconds the first note comes round again. In a game you can let the player’s position choose the blend.')}</p>
        ${track(t,'prism',root,'Prism',' / 0:16','wav')}
        <div class="prism-tools">
          <button type="button" hidden aria-pressed="false" data-repeat>↻ ${t('繰り返す','Repeat')}</button>
          <a href="${root}assets/prism.wav" download="Prism.wav">WAV ↓</a>
          <a href="${source}examples/prism.score.json">${t('譜面','Score')}</a>
          <a href="${dev}#loop">${t('作り方','Make the loop')} →</a>
        </div>
      </div>
      <figure data-blend="${JSON.stringify(route)}">
        <svg viewBox="0 0 576 344" aria-hidden="true">
          <defs><linearGradient id="spectrum"><stop stop-color="#ffc979"/><stop offset=".5" stop-color="#9cebd5"/><stop offset="1" stop-color="#bba8ff"/></linearGradient></defs>
          <g stroke="url(#spectrum)" fill="none">
            ${[1,.84,.68,.52,.36,.2].map(r=>`<path d="M92 280 288 52 484 280Z" transform="translate(288 204) scale(${r}) translate(-288 -204)" opacity=".34"/>`).join('')}
            <polyline points="${route.map(([,x,y])=>[x,y].join(',')).join(' ')}" stroke-width="3"/>
          </g>
          ${labels}
          <g data-cursor transform="translate(92 280)">
            <circle r="22" fill="#fff" opacity=".13"/><circle r="12" fill="#fff" stroke="#18192d" stroke-width="3"/>
          </g>
        </svg>
        <figcaption>${t('三つの頂点が、それぞれの編成を表します。','Each corner represents one complete mix.')}</figcaption>
        <div class="shares" hidden>${vertices.map(([, , ,color,label])=>`<span style="color:${color}">${label} <b></b></span>`).join('')}</div>
      </figure>
    </div>
  </section>`;
}
