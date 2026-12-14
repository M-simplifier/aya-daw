import { writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { version, site } from './media.mjs';
import { choices, circuit, firstVoice } from './music.mjs';
import { grid, star } from './score-art.mjs';
import { guide } from './guide.mjs';
import { prism } from './prism.mjs';
import { clocks, tide } from './clocks.mjs';

const base = 'https://m-simplifier.github.io/aya-daw/';
const repository = 'https://github.com/M-simplifier/aya-daw';
const source = repository + '/blob/main/';
const downloads = repository + '/releases/download/v' + version + '/';
const release = repository + '/releases/tag/v' + version;
const zip = downloads + 'Aya-Windows-x64.zip';
const routes = ['', 'en/', 'developers/', 'en/developers/'];
const esc = str => str.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;');
const mark = `<svg viewBox="0 0 48 38" width="37" height="32" fill="none" stroke="currentColor" stroke-width="3.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
  <path d="M3 31L16 7L29 31L42 7M14 31L27 7L40 31"/></svg>`;
const download = '<svg viewBox="0 0 20 20" width="17" height="17" stroke="currentColor" stroke-width="1.6" fill="none" aria-hidden="true"><path d="M10 2v11m-5-5 5 5 5-5M3 14v3h14v-3"/></svg>';
const arrow = '<span aria-hidden="true">↗</span>';
const play = '<svg viewBox="0 0 24 24" width="24" height="24" fill="currentColor" aria-hidden="true"><path class="start" d="M6 3v18l15-9Z"/><path class="pause" d="M5 4h5v16H5ZM14 4h5v16h-5Z"/></svg>';
const track = (t, name, root, title, time = '', format = 'mp3') => `
  <div class="player" data-player>
    <audio preload="none" controls src="${root}assets/${name}.${format}" aria-label="${title}"></audio>
    <div class="transport" hidden>
      <button type="button" class="toggle" data-title="${title}" aria-label="${t('再生','Play')} · ${title}">${play}</button>
      <div class="timeline">
        <div class="track-title"><strong>${title}</strong><span class="clock">0:00${time}</span></div>
        <input type="range" min="0" max="100" value="0" step=".1" disabled aria-label="${t('再生位置','Position')} · ${title}">
      </div>
    </div>
    <p class="warning" role="status" hidden>${t('再生できません。','Playback failed.')} <a href="${root}assets/${name}.${format}" download>${t(format.toUpperCase()+'を保存','Download '+format.toUpperCase())}</a></p>
  </div>`;

function home({t, root, assets, dev}) {
  const jump = (at, time, caption) => `<button type="button" data-jump="${at}"><span>${time}</span> ${caption}</button>`;
  const scenes = [
    ['studio',t('編曲と音色','Arrangement'),t('『AURORA』の合唱パート。下のピアノロールで音符を、右のパネルで母音を調整します。','AURORA’s choir part, with its notes in the piano roll and vowel controls on the right.')],
    ['ai','With AI',t('内蔵の例を使い、選んだ箇所だけを2半音高くした提案と原曲を比べます。','The built-in example compares the original with a proposal to raise one passage by two semitones.')],
    ['mixer',t('ミキサー','Mixer'),t('合唱を二つの残響に送る量を、右のパネルで調整します。','The choir channel with separate send levels for two reverbs on the right.')]
  ];
  return `<main id="main">
  ${clocks({t,version,root,assets,dev,track})}
  ${prism({t,root,version,dev,track,source})}
  ${tide({t,root,assets,dev,track})}
  <section class="cover archive" aria-labelledby="chime-title" id="aurora">
    <div class="wrap sleeve">
      <div class="pitch">
        <p class="tag">150 BPM <span>/</span> AURORA</p>
        <h2 id="chime-title">${t('鐘はいつ、<br>1拍目に戻る？','When does the bell<br>return to beat one?')}</h2>
        <p class="lead">${t('Ayaで、4拍子の曲に八分音符13個おきに鳴る鐘を置きました。三つの音が再び小節の頭で鳴るはずの瞬間、歌声が旋律を引き継ぎます。','In Aya, we set a three-note chime to repeat every thirteen eighth notes in 4/4. Listen for the voice that takes over when the tune returns to the downbeat.')}</p>
      </div>
      <figure class="record">
        ${star()}
        <figcaption>${t('円は1小節。冒頭の鐘が鳴るたびに点が移ります。&amp; は裏拍です。','The dial tracks the opening chimes in one bar. &amp; marks an offbeat.')}</figcaption>
      </figure>
      <div class="recording">
        ${track(t,'aurora',root,t('AURORA　十三番目の鐘','AURORA · The Thirteenth Chime'))}
        <div class="cue" hidden>
          ${jump(0,'0:00',t('鐘','Chime'))}${jump(firstVoice-2.6,'0:18.2',t('歌の直前','Voice'))}${jump(154.6,'2:34.6',t('最後の鐘','Final chimes'))}
        </div>
        <div class="files">
          <a href="${downloads}aurora.aya">${download} ${t('編集用ファイル','Edit in Aya')} <span>.aya</span></a>
          <a href="${assets}aurora.score.json" download>${t('譜面','Score')} JSON</a>
          <a href="${downloads}aurora.wav">WAV <span>24 bit</span></a>
        </div>
      </div>
    </div>
  </section>

  <section class="experiment wrap" id="experiment" aria-labelledby="compare">
    <div class="note">
      <p class="tag">01 <span>/</span> ${t('聴き比べ','Listening study')}</p>
      <h2 id="compare">${t('鐘を鳴らす間隔を<br>変えてみる。','What if the bell<br>comes in sooner?')}</h2>
      <p>${t('Ayaでは、音型の長さを小節の途中で区切れます。『AURORA』の冒頭と同じ三音を、低音とドラムに重ねました。八分音符をいくつ数えてから、また鐘を鳴らしますか。','In Aya, a pattern can end in the middle of a bar. Here are the three notes that open AURORA over a simple bass and drum part. How many eighth notes should go by before they repeat?')}</p>
      <p>${t('低音が1拍目の目印です。16個ならいつも一緒。13個にすると、鐘は表も裏もすべての位置で鳴り始めます。','The bass marks beat one. With sixteen eighth notes the chime always starts on the bass. With thirteen, it visits every beat and every offbeat.')}</p>
      <a class="text-link" href="${dev}#math">${t('13個ですべての拍を通る理由','See why thirteen works')} ${arrow}</a>
    </div>
    ${comparison(t, root, assets)}
  </section>

  <section class="studio" id="studio" aria-labelledby="session-title">
    <div class="wrap">
      <p class="tag">02 <span>/</span> ${t('Ayaで作曲する','Inside the studio')}</p>
      <div class="headline-pair">
        <h2 id="session-title">${t('一度だけ、音を変える。','Change one note, just once.')}</h2>
        <p>${t('同じ音型が何度も流れる曲で、3回目の最後の音だけを少し高くしたい。元の音型を直せば全部が変わります。Ayaなら、演奏する順に並んだ音符から、その一音だけを選んで直せます。','Say you want to raise the last note of the third repeat by a fraction of a semitone. Editing the shared pattern would change every repeat. In Aya, you can pick out one occurrence and change it on its own.')}</p>
      </div>
      <figure class="capture">
        <div class="views" role="group" aria-label="${t('Ayaの制作画面','Aya screenshots')}">
          ${scenes.map(([id,title,alt],i) => `<a href="${assets}aya-${id}.jpg" data-caption="${alt}" aria-current="${i===0}">${title}</a>`).join('')}
        </div>
        <a class="full" href="${assets}aya-studio.jpg" aria-label="${t('制作画面を原寸で見る','Open full-size screenshot')}"><img src="${assets}aya-studio.jpg" width="1600" height="1000" loading="lazy" alt="${scenes[0][2]}"></a>
        <figcaption><span><small>Aya 0.3</small> · <span class="description" aria-live="polite">${scenes[0][2]}</span></span><a class="full" href="${assets}aya-studio.jpg">${t('拡大','Full size')} ${arrow}</a></figcaption>
      </figure>
      <div class="essays">
        <article>
          <h3>${t('鍵盤から指を離したら。','Let go of the keys')}</h3>
          <p>${t('ピアノで同じ六つの音を三度弾いてみましょう。最初はペダルを踏まず、次は半分、最後は深く。指を離して高いソを弾いたとき、低いラはまだ聞こえますか。','Play the same six piano notes three times. Try a dry bar, a half pedal, then a deep pedal. When you lift your fingers and play the high G, can you still hear the low A?')}</p>
          <a href="${source}docs/instruments.md">${t('ペダルを試す3小節の譜面','A three-bar pedal study')} ${arrow}</a>
        </article>
        <article>
          <h3>${t('ベースに母音を歌わせる。','Make a bass talk')}</h3>
          <p>${t('音源を「破砕」にして、試奏で低いファ（F1）を長く伸ばします。母音が行ったり来たりするのを聴いたら、今度は同じ音を短く何度も。頭の「ガッ」が拍を刻みます。','Choose 破砕 (Fracture) and hold a low F1. Listen for the vowel opening and closing. Tap the same key in short bursts and the consonant at the start becomes a rhythm.')}</p>
          <a href="${source}docs/fracture.md">${t('4小節で音の動きを変える','Make four bars with Fracture')} ${arrow}</a>
        </article>
        <article>
          <h3>${t('伸ばした弦を半音下げる。','Bend a held string')}</h3>
          <p>${t('弓を返さずに音を半音下げ、そっと戻す。ピッチベンドの線を描くと、そのトラックで鳴っている音が一緒に曲がります。独奏の弦だけを動かすなら、伴奏とトラックを分けましょう。','Dip a sustained bowed note by a semitone and ease it back. The bend affects every sounding note in a track. Give the solo string its own track to keep the accompaniment steady.')}</p>
          <a href="${source}docs/bend.md">${t('音の高さを動かす4点','A bend in four points')} ${arrow}</a>
        </article>
        <article>
          <h3>${t('音の高さも、音色も。','Between the keys')}</h3>
          <p>${t('半音の間も使えます。たとえば譜面に60.25と書くと、ドより25セント高い音になります。音の立ち上がりや余韻、母音の響きも調整できます。','Set the pitch to 60.25 to hear a note 25 cents above middle C. Shape the attack and release, then draw out the vowel sounds of a synthesizer.')}</p>
          <a href="${source}docs/instruments.md">${t('合唱、弦、ガラスの音作り','Choir, strings and glass')} ${arrow}</a>
        </article>
        <article>
          <h3>${t('AIに頼む範囲を決める。','Give an AI a part to edit')}</h3>
          <p>${t('「With AI」で1小節を選び、依頼文と譜面をコピー。好きなAIに渡し、返ってきた提案を貼り付けます。前後を含めて聴き比べ、気に入ったら採用します。','Select one bar in With AI. Copy the request and score to an AI tool of your choice, then paste its proposal back into Aya. Compare both versions in context before you decide.')}</p>
          <a href="${dev}#edit">${t('一音だけ変えた曲を聴く','Hear a one-note edit')} ${arrow}</a>
        </article>
        <article>
          <h3>${t('出来事をリズムにする。','Play a memory back')}</h3>
          <p>${t('ゲームで跳んだ瞬間を記録しておく。その間隔を別の楽器で繰り返せば、遊び方によって違うリズムの曲ができます。','Log the moments a player jumps in a game. Have another instrument repeat the timing of those jumps to make a different arrangement for each run.')}</p>
          <a href="${dev}#events">${t('二つの演奏を聴く','Hear both arrangements')} ${arrow}</a>
        </article>
        <article>
          <h3>${t('映像の一瞬に合わせる。','Score a cut')}</h3>
          <p>${t('「映像」で動画と環境音を開き、場面が切り替わる時刻に印をつけます。小節の頭でぴたりと音が鳴るように、拍と秒の対応を決められます。','Open a local video and ambience track in 映像 (Film). Mark a scene change in seconds and tie a musical downbeat to that exact moment.')}</p>
          <a href="${source}docs/film.md">${t('映像と曲を合わせる手順','Working with picture')} ${arrow}</a>
        </article>
        <article>
          <h3>${t('旋律に場所を空ける。','Make room for the melody')}</h3>
          <p>${t('伴奏に歌声が埋もれたら、歌が鳴る間だけ、伴奏の一部の周波数帯を抑えます。二つの音に同じ残響をかけて、同じ部屋で鳴らすこともできます。','If the lead gets buried, turn down a band of the backing part only while the lead sings. Send both tracks to the same reverb to place them in one room.')}</p>
          <a href="${source}docs/mixer.md">${t('ミキサーの設定例','Mixer recipe')} ${arrow}</a>
        </article>
        <article>
          <h3>${t('余韻ごとループにする。','Keep the tail in the loop')}</h3>
          <p>${t('ゲームに使う短い曲なら、終わりの余韻を先頭に重ねて、ちょうど指定した長さのWAVに。楽器ごとに分けた音声も書き出せます。','For a game loop, fold the ring of the last note into the start of a WAV of exactly the chosen length. Export individual tracks when you need separate layers.')}</p>
          <a href="${source}docs/export.md">${t('書き出しの指定方法','Export settings')} ${arrow}</a>
        </article>
      </div>
    </div>
  </section>

  <section class="wrap getting" id="start" aria-labelledby="start-title">
    <div>
      <p class="tag">03 <span>/</span> ${t('ダウンロード','Get started')}</p>
      <h2 id="start-title">${t('自分の手で鳴らす。','Make it yours.')}</h2>
      <a class="button" href="${zip}">${download} ${t('Windows版をダウンロード','Download for Windows')}</a>
      <p class="small">v${version} · Windows x64 · ZIP · <a href="${release}">${t('リリース情報','Release notes')}</a></p>
      <p class="small">${t('操作画面は日本語です。音声出力は WASAPI、48 kHz ステレオです。','The editor is in Japanese. Audio output uses WASAPI at 48 kHz stereo.')}</p>
    </div>
    <ol>
      <li><h3>${t('フォルダーごと展開する','Extract the whole ZIP')}</h3><p>${t('書き込みできる場所に展開し、<code>Launch.cmd</code> をダブルクリックします。ブラウザーに制作画面が開きます。音を鳴らすのはPC上で動く専用のプログラムです。','Extract it to a writable folder. Double-click <code>Launch.cmd</code> to open the editor in your browser. A separate program on your PC plays the music.')}</p></li>
      <li><h3>${t('二台のピアノを聴く','Open the piano duet')}</h3><p>${t('「開く」で <code>examples/orbit.aya</code> を選び、「再生」を押します。左右のピアノの色がついた部分を選ぶと、下の鍵盤に音符が並びます。','Choose 開く (Open), select <code>examples/orbit.aya</code> and press 再生 (Play). Pick a colored clip to see that piano’s notes in the piano roll below.')} <a href="${dev}#weave">${t('譜面から時計を作り直す','Rebuild the clocks from the score')} →</a></p></li>
      <li><h3>${t('編集を残す','Keep your changes')}</h3><p>${t('「保存」で次に編集する .aya を、「書き出す」で聴くためのWAVを作ります。終了するときは、保存してから <code>Close.cmd</code> を実行します。','Use 保存 (Save) to keep an editable .aya and 書き出す (Export) to make a WAV for listening. After saving, run <code>Close.cmd</code> to quit.')}</p></li>
    </ol>
  </section>
</main>`;
}

export function comparison(t, root, assets) {
  const choicesHTML = choices.map(n => `<button type="button" aria-pressed="${n===13}" data-period="${n}">${n} <small>${t('個','♪')}</small></button>`).join('');
  const info = n => {
    const count = circuit(n).length, bars = count*n/8;
    return t(`始まりは${count}か所。${bars}小節で一巡します。`,
      `${count} starting ${count===1?'position':'positions'}. Back on beat one after ${bars} bars.`);
  };
  const panels = choices.map(n => `<figure data-study="${n}" class="example">
    <figcaption>${t(`八分音符${n}個分`,`${n} eighth notes`)} · ${n/2} ${t('拍','beats')}</figcaption>
    ${grid(n)}
    <p class="insight">${info(n)}</p>
    ${track(t,'chime-'+n,root,t(`鐘とリズム隊 · ${n}個`,`Chime &amp; rhythm · ${n}`))}
    <div class="mini-files"><span>150 BPM · 4/4</span><a href="${assets}chime-${n}.score.json" download>${download} ${t('この譜面を保存','Download score')}</a></div>
  </figure>`).join('');
  return `<div class="study" data-comparison>
    <div class="period" hidden role="group" aria-label="${t('鐘の間隔を八分音符の数で選ぶ','Chime interval in eighth notes')}">${choicesHTML}</div>
    <p class="explain">${t('1行が鐘の1回分です。点は最初の音が鳴る拍を示します。','Each row is one chime. The dot shows where its first note falls.')}</p>
    <div class="sr" role="status"></div>
    ${panels}
  </div>`;
}

function page(route) {
  const isJa = !route.startsWith('en/'), technical = route.endsWith('developers/');
  const lang = isJa?'ja':'en';
  const t = (ja,en) => isJa?ja:en;
  const root = route ? '../'.repeat(route.split('/').length-1) : './';
  const assets = root+'assets/';
  const musician = root + (isJa?'':'en/');
  const dev = musician + 'developers/';
  const peer = root + (isJa?'en/':'') + (technical?'developers/':'');
  const section = technical?'developers/':'';
  const title = technical ? t('Aya 開発者ガイド | Haskellで二台のピアノの時間を変える','Aya for developers | Two clocks for one score in Haskell')
   : t('Aya | Windowsで作曲するオープンソースのDAW','Aya | Open-source music studio for Windows');
  const description = technical
    ? t('同じ譜面に二つの時計を与え、左右のピアノが離れて再会する曲をHaskellで作ります。音符の時刻と強さを変える仕組み、波と息の合成、編集や試聴のコマンドを紹介します。','Set two pianos on separate clocks in Aya. Follow the Haskell code that moves notes and samples dynamics, synthesize waves and breath, and try the commands yourself.')
    : t('AyaはWindowsで動く音楽制作ソフトです。同じ譜面を二つの時計で演奏したピアノ曲を聴き比べ、譜面をダウンロードできます。波音がレの音になる作品や、微分音の作曲も試せます。','Hear two pianos play the same score on different clocks. Download their score, explore a synthesized seascape and compose in Aya, an open-source music studio for Windows.');
  const context = {t, root, musician, dev, assets, source, version, repository, comparison, track, esc, arrow};
  return `<!doctype html>
<html lang="${lang}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>${title}</title>
  <meta name="description" content="${description}">
  <link rel="canonical" href="${base+route}">
  <link rel="alternate" hreflang="ja" href="${base+section}">
  <link rel="alternate" hreflang="en" href="${base+'en/'+section}">
  <link rel="alternate" hreflang="x-default" href="${base+section}">
  <meta property="og:url" content="${base+route}">
  <meta property="og:title" content="${title}">
  <meta property="og:type" content="website">
  <meta property="og:description" content="${description}">
  <meta property="og:image" content="${base}assets/aya-studio.jpg">
  <meta name="twitter:card" content="summary_large_image">
  <meta name="theme-color" content="#11182d">
  <link rel="icon" href="${assets}mark.svg">
  <link rel="stylesheet" href="${root}style.css">
  <script defer src="${root}main.js"></script>
  <script type="application/ld+json">${JSON.stringify({'@context':'https://schema.org','@type':'SoftwareApplication',name:'Aya',softwareVersion:version,applicationCategory:'MultimediaApplication',operatingSystem:'Windows x64',downloadUrl:zip,url:base})}</script>
</head>
<body class="${technical?'technical':'music'}">
<a class="skip-link" href="#main">${t('本文へ','Skip to content')}</a>
<header class="masthead">
  <div class="wrap">
    <a class="brand" href="${musician}" aria-label="Aya">${mark}Aya</a>
    <nav aria-label="${t('メイン','Main')}">
      <a href="${musician}"${technical?'':' aria-current="page"'}>${t('音楽をつくる','Musicians')}</a>
      <a href="${dev}"${technical?' aria-current="page"':''}>${t('開発者向け','Developers')}</a>
    </nav>
    <a class="language" lang="${t('en','ja')}" hreflang="${t('en','ja')}" href="${peer}">${t('English','日本語')}</a>
    <a class="button compact" href="${musician}#start">${download} ${t('ダウンロード','Download')}</a>
  </div>
</header>
${technical?guide(context):home(context)}
<footer>
  <div class="wrap">
    <a class="brand" href="${musician}">${mark}Aya</a>
    <div class="foot-links">
      <a href="${dev}">${t('開発者ガイド','Developer guide')}</a>
      <a href="${repository}">GitHub ${arrow}</a>
      <a href="${source}LICENSE">${t('Ayaのコード（MIT）','Aya code (MIT)')}</a>
      <a href="${source}THIRD-PARTY.md">${t('同梱ソフトウェアのライセンス','Third-party notices')}</a>
    </div>
  </div>
</footer>
</body>
</html>
`;
}

export function pages() {
  return routes.map(route => ({route, name:route+'index.html', html:page(route).replace(/[ \t]+$/gm,'')}));
}
if (path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  for (const {name,html} of pages()) writeFileSync(path.join(site,name), html);
}
