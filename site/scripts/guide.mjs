import { readFileSync } from 'node:fs';
import path from 'node:path';
import { repo } from './media.mjs';
import { pianoRoll } from './clocks.mjs';

// Quote the implementation and fail if its contract changes without review.
function excerpt(file, pattern) {
  const text = readFileSync(path.join(repo, file), 'utf8').replaceAll('\r\n','\n');
  const match = text.match(pattern);
  if (!match) throw new Error('Update the guide for ' + file);
  return match[0].trim();
}

export function guide({t, esc, root, assets, source, repository, arrow, comparison, track, musician, version}) {
  const ref = (name,label=name) => `<a href="${source}${name}">${label} ${arrow}</a>`;
  const code = (name, text, copy=false) => `<figure class="listing">
    <figcaption>${name}${copy?`<button type="button" class="copy" hidden>${t('コピー','Copy')}</button>`:''}</figcaption>
    <pre tabindex="0"><code>${esc(text)}</code></pre>
  </figure>`;
  const ps = text => code('PowerShell',text,true);
  const step = (n, label) => `<p class="tag">${n} <span>/</span> ${label}</p>`;
  const compile = 'src/Aya/Compile.hs', engine = 'src/Aya/EnginePlan.hs', conductor = 'src/Aya/Conductor.hs';
  const prepare = 'audio/Aya/Audio/Plan.hs';
  const nodes = [
    ['weave',t('二つの時計','Two clocks')],['field',t('環境音','Field')],
    ['math', t('周期','Rhythm')],['build',t('譜面','Scores')],['clock',t('時刻と音声','Time &amp; audio')],
    ['edit',t('部分編集','Edits')],['events',t('イベント','Events')]
  ];
  return `<main id="main">
  <section class="cover tech-cover">
    <div class="wrap demonstration">
      <div>
      <p class="tag">Aya <span>/</span> ${t('開発者ガイド','Developer guide')} <span>/</span> v${version}</p>
      <h1>${t('一つの「ファ」が、<br>二度鳴るまで。','One written F.<br>Two moments in time.')}</h1>
      <p class="lead">${t('『二つの時計、一つの星』では、同じ位置に書いたファが、左のピアノで14.5秒、右のピアノで約17.33秒に鳴ります。24秒では二人の拍がぴたりとそろいます。Haskellでこの時間差を作ってみましょう。','In Two Clocks, One Star, the same written F sounds on the left at 14.5 seconds and on the right at about 17.33 seconds. At 24 seconds the pianists meet again. Here is how Aya does it in Haskell.')}</p>
      <p class="hero-links"><a href="${musician}#listen">${t('ピアノを聴き比べる','Compare the pianos')} →</a><a href="${repository}">GitHub ${arrow}</a></p>
      </div>
      ${pianoRoll({t,root,track})}
    </div>
  </section>
  <nav class="chapters wrap" aria-label="${t('目次','Chapters')}">
    ${nodes.map(([id,label],i)=>`<a href="#${id}"><span>0${i+1}</span> ${label}</a>`).join('')}
  </nav>

  <article class="wrap chapter" id="weave">
    <div>${step('01',t('二つの時計','Two clocks'))}<h2>${t('左右で弾く速さを<br>変える。','Two readings of<br>the same score.')}</h2></div>
    <div class="prose">
      <p>${t('Windows版を展開したフォルダーでPowerShellを開きます。<code>straight.aya</code> は二人が同じ速さで弾く曲です。そこに <code>weave</code> で二人分の時計とタッチの強弱を指定し、別の曲として保存します。','Open PowerShell in the extracted Windows folder. Build a project where the two pianists play together. Then give each player a clock and a touch curve with <code>weave</code> and save the result as a separate project.')}</p>
      ${ps(String.raw`.\aya-score.exe build examples/orbit.score.json straight.aya
.\aya-score.exe weave straight.aya examples/orbit.weave.json orbit.aya
.\aya-score.exe render orbit.aya orbit.wav`)}
      <p>${t('8秒から始まる32拍に注目します。この区間だけ、始まりを0拍と数え直します。時計の点 <code>[16, 13]</code> は「譜面の16拍目を13拍の位置で弾く」という指示です。点の間は直線でつなぎます。','Consider the 32-beat passage starting eight seconds in. Count from zero at the start of this passage. The point <code>[16, 13]</code> maps written beat 16 to performed beat 13. Between points the clock follows a straight line.')}</p>
      <figure class="calculation">
        <table>
          <tbody>
            <tr><th scope="row">${t('譜面の拍','Written')}</th><td>0</td><td>8</td><td>16</td><td>24</td><td>32</td></tr>
            <tr><th scope="row">${t('左の演奏','Left')}</th><td>0</td><td>6</td><td>13</td><td>22</td><td>32</td></tr>
            <tr><th scope="row">${t('右の演奏','Right')}</th><td>0</td><td>10 ²⁄₇</td><td>18 ²⁄₃</td><td>25 ³⁄₅</td><td>32</td></tr>
          </tbody>
        </table>
        <figcaption>${t('同じ音符をいつ弾くか。1拍は0.5秒です。','When each player reaches a written beat. One beat lasts half a second.')}</figcaption>
      </figure>
      <p>${t('右の時計には、左の逆関数を使います。左が13拍から22拍まで進む間、譜面では16拍から24拍まで進みます。16は13から22までのちょうど3分の1。だから右のファは16拍に8拍の3分の1を足した位置です。','The right piano uses the inverse clock. To find the right piano’s F, ask which written beat the left clock sends to 16. The value 16 is one third of the way from 13 to 22, so the answer is one third of the way from 16 to 24.')}</p>
      <p class="formula">L　8 + 13 ÷ 2 = 14.5 s<br>R　8 + (16 + 8 ÷ 3) ÷ 2 ≈ 17.33 s</p>
      <p>${t('区間の両端は動かしません。32拍後、曲頭から24秒の位置でそろいます。次の区間では二つの時計を順に適用し、16拍ごとに二人が出会います。逆にたどるときは、後に適用した時計から戻します。','Both clocks fix the endpoints. The pianists meet after 32 beats, 24 seconds into the recording. In the next passage Aya composes two clocks, with a reunion every 16 beats. To undo a composition, undo the last clock first.')}</p>
      ${code(ref('src/Aya/Time.hs'),excerpt('src/Aya/Time.hs',/^inverse ::[^\n]+\ninverse [^\n]+/m)+'\n\n'+excerpt('src/Aya/Time.hs',/^pull ::[^\n]+\npull [^\n]+/m))}
      <p>${t('音符をいつ鳴らすかは <code>advance</code> で求めます。強さは、実際に弾く瞬間のタッチを <code>pull</code> で譜面の側から読み取ります。左のファなら、強さの曲線を読むのは16拍でなく13拍の位置です。','The function <code>advance</code> moves a note into performance time. To read the performer’s dynamics at that instant, <code>pull</code> brings the touch curve back to score time. For the F on the left, the curve is sampled at performed beat 13.')}</p>
      <p>${t('表紙の針が答えるのは反対向きの問いです。今鳴っている音から、二人が譜面のどこを読んでいるかを逆算します。時刻に応じて値が変わるものを関数として扱う考え方は、','The dials on the front page answer the reverse question. At this playback time, which beat is each pianist reading? For a foundation in treating a changing value as a function of time, see ')}<a href="https://conal.net/papers/icfp97/">Functional Reactive Animation</a>${t(' でも論じられています。','.')}</p>
      <p class="sources">${ref('docs/time.md',t('時計を書き換える','Change a clock'))} ${ref('src/Aya/Weave.hs','Weave.hs')} ${ref('tests/clocks/Main.hs',t('法則のテスト','Test the laws'))} ${ref('examples/orbit.score.json','orbit.score.json')} ${ref('examples/orbit.weave.json','orbit.weave.json')}</p>
    </div>
  </article>
  <div class="band">
    <article class="wrap chapter" id="field">
      <div>${step('02',t('環境音','Field'))}<h2>${t('波の中の息を、<br>一度取り出す。','Isolate the breath<br>inside a wave.')}</h2></div>
      <div class="prose">
        <p>${t('表紙の「Second Swell」は12秒の合成音です。同じ譜面を二度渡し、二度目だけ <code>breath</code> を指定すると、波に重ねた吐息だけを聴けます。','Second Swell is a twelve-second synthesized scene. Render its score twice. Add <code>breath</code> to the second command to hear just the breath layered into the water.')}</p>
        ${ps(String.raw`.\aya-score.exe field render examples/field/second-swell.json swell.wav
.\aya-score.exe field render examples/field/second-swell.json air.wav breath`)}
        <p>${t('譜面の <code>air</code> は5.42秒から、<code>reed</code> は6.18秒から始まります。息と重なるうちに、共鳴音が290.2 Hzから293.6648 Hzまで上がり、レの音が残ります。','The gesture called <code>air</code> starts at 5.42 seconds. At 6.18 seconds <code>reed</code> joins it. The resonance rises from 290.2 Hz to 293.6648 Hz, leaving a D as the breath fades.')}</p>
        <p class="sources"><a href="${musician}#swell">${t('合成した波を聴く','Hear Second Swell')} →</a> ${ref('docs/field.md','Field')} ${ref('src/Aya/Field.hs','Field.hs')}</p>
      </div>
    </article>
  </div>
  <section class="wrap experiment" id="math">
    <div class="note">
      ${step('03',t('周期','Rhythm'))}
      <h2>${t('13個で、なぜ<br>全部の拍を通る？','Why does thirteen<br>reach every beat?')}</h2>
      <p>${t('4拍子の1小節を八つに分け、先頭を0とします。八分音符13個おきに鐘を鳴らすなら、次の位置は今の位置に13を足し、8で割った余りです。','Number the eight eighth notes in a 4/4 bar from zero. Add thirteen to the current position, then take the remainder after dividing by eight.')}</p>
      <p class="formula">0 → 5 → 2 → 7 → 4 → 1 → 6 → 3 → 0</p>
      <p>${t('間隔を <var>n</var> 個とすると、一巡するまでの回数は <code>8 / gcd(8, n)</code>。13と8の最大公約数は1なので、8回で元に戻ります。12なら2回、16なら毎回です。','For a gap of <var>n</var> eighth notes, a full cycle takes <code>8 / gcd(8, n)</code> repeats. Thirteen and eight are coprime, so the chime visits all eight positions. Twelve visits two. Sixteen stays on beat one.')}</p>
      <p>${t('この比較用の譜面では、音型 <code>strike</code> の <code>length</code> だけを変えています。単位は四分音符です。','The three study scores differ in a single field, the <code>length</code> of the pattern <code>strike</code>, in quarter notes.')}</p>
    </div>
    ${comparison(t,root,assets)}
  </section>

  <div class="band">
    <article class="wrap chapter" id="build">
      <div>${step('04',t('譜面','Scores'))}<h2>${t('JSONの譜面を<br>演奏する。','Play a JSON score.')}</h2></div>
      <div class="prose">
        <p>${t('比較用の','Download the')} <a download href="${assets}chime-13.score.json">chime-13.score.json</a> ${t('を保存します。Windows版を展開したフォルダーにこの譜面を置き、同じ場所でPowerShellを開きます。','study score into the extracted Windows folder, then open PowerShell there.')}</p>
        ${ps(String.raw`.\aya-score.exe build chime-13.score.json chime.aya
.\aya-score.exe inspect chime.aya
.\aya-score.exe render chime.aya chime.wav`)}
        <p>${t('<code>build</code> で編集用の曲を作り、<code>inspect</code> で反復を含む音符数を確認します。<code>render</code> は余韻を含む24ビットのWAVを書き出します。画面や音声デバイスを立ち上げる必要はありません。','The first command builds an editable project. The second counts the notes after expanding repeats. The third writes a 24-bit WAV, including the release tails. No editor or audio device is required.')}</p>
        <p>${t('音型の最初の音を表す配列は <code>[0, 0.23, 66, 0.97]</code>。順に、開始拍、長さ、音高、強さです。音高66はF♯4。66.25に変えてもう一度書き出すと、25セント高い音になります。','The first note of the chime is <code>[0, 0.23, 66, 0.97]</code>. The values give its start, duration, pitch and velocity. Change the pitch from 66 (F♯4) to 66.25, then render again to raise it by 25 cents.')}</p>
        ${code(ref(compile),excerpt(compile,/^frequencyFor ::[^\n]+\nfrequencyFor [^\n]+/m))}
        <p>${t('音を伸ばしたまま高さを変えるときは、トラックの <code>bend</code> に半音単位の変化を書きます。付属の','To change pitch while a note is ringing, draw a track’s <code>bend</code> in semitones. At 5.6 seconds in ')} ${ref('examples/growl.score.json','Jawbreaker')} ${t('では、5.6秒から「破砕」の低いファが1オクターブ上から滑り降ります。','the last F slides down an octave on the Fracture bass.')}</p>
        <p class="sources">${ref('docs/bend.md','Bend')} ${ref('docs/fracture.md','Fracture')} ${ref('audio/Aya/Audio/Piano.hs','Piano.hs')}</p>
        <p class="sources">${ref('docs/score-cli.md',t('譜面の書式','Score format'))} ${ref('score/Score.hs')} <a href="${assets}aurora.score.json" download>AURORA · JSON ↓</a></p>
      </div>
    </article>
  </div>

  <article class="wrap chapter" id="clock">
    <div>${step('05',t('時刻と音声','Time &amp; audio'))}<h2>${t('拍のまま計算して、<br>最後に丸める。','Keep the beat.<br>Round at the end.')}</h2></div>
    <div class="prose">
      <p>${t('この譜面では、毎分150拍なので1拍は0.4秒。曲頭をフレーム0とすると、2回目の鐘は <code>6.5 × 0.4 × 48,000 = 124,800</code> で鳴り始めます。ステレオの左右一組で1フレームです。','At 150 BPM, each beat lasts 0.4 seconds. Counting from frame zero gives <code>6.5 × 0.4 × 48,000 = 124,800</code> for the second chime. One frame holds a pair of stereo samples.')}</p>
      <p>${t('<code>compileProject</code> は、音型をクリップの長さだけ繰り返し、個々の音に出番を割り当てます。同時に、テンポの変化や、指定した拍を映像の時刻に合わせるための情報をまとめ、拍と秒の対応を決めます。','The pure function <code>compileProject</code> repeats patterns to fill clips, giving each occurrence a place in the song. It also builds a timeline from tempo changes and any sync points that tie beats to times in a film.')}</p>
      ${code(ref(conductor),excerpt(conductor,/^beatToFrame ::[^\n]+\nbeatToFrame [^\n]+\n\nsecondsToFrame ::[^\n]+\nsecondsToFrame [^\n]+/m))}
      <p>${t('仮に、ある音の開始と終了がフレーム換算で10.4と20.8だとします。両端を丸めると10から21までの11フレーム。長さの10.4だけを丸めると10フレームになり、次の音までにすき間ができます。そこで <code>toAudioPlan</code> は両端を変換してから引き算します。','Suppose a note runs from frame 10.4 to 20.8. Rounding both boundaries gives 11 frames, from 10 up to 21. Rounding the duration of 10.4 on its own would give 10 frames and leave a gap before the next note. So <code>toAudioPlan</code> converts both boundaries before subtracting.')}</p>
      ${code(ref(engine),excerpt(engine,/let start = frame \(resolvedStart note\)\n +duration = [^\n]+/).replace(/\n +duration/, '\n    duration'))}
      <p>${t('<code>preparePlan</code> が演奏の準備を整えた後、独立したGHCプロセスで音を合成し、WASAPIに渡します。ブラウザーは編集を担当します。このページの試聴用MP3は、Ayaで書き出したWAVを圧縮したものです。','After <code>preparePlan</code> prepares the playback data, a separate GHC process synthesizes audio for WASAPI. The browser hosts the editor. The previews on this page are MP3 encodings of Aya’s WAV exports.')}</p>
      <p class="sources">${ref('docs/conductor.md',t('時刻の指定','Timeline'))} ${ref(prepare,'Plan.hs')} ${ref('audio/Aya/Audio/Kernel.hs','Kernel.hs')} ${ref('audio/Aya/Audio/Reference.hs','Reference.hs')} ${ref('docs/audio-validation.md',t('検証方法','Audio tests'))}</p>
    </div>
  </article>

  <div class="band">
    <article class="wrap chapter" id="edit">
      <div>${step('06',t('部分編集','Edits'))}<h2>${t('一音だけの<br>変更案を試す。','Propose a change<br>to one note.')}</h2></div>
      <div class="prose">
        <p>${t('「Four Answers」の6秒あたりに注目してください。3回目の最後の一音だけを25セント高くし、少し遅らせて、短く弱くしました。4小節目の鐘は同じ音型を使っていますが、元のままです。','Listen around six seconds into Four Answers. Only the last note of the third repeat moves up 25 cents. It comes in a little later, shorter and softer. The bell in bar four keeps playing the original pattern.')}</p>
        <div class="pair">
          ${track(t,'original',root,t('Four Answers · 元の曲','Four Answers · Original'))}
          ${track(t,'revised',root,t('Four Answers · 変更後','Four Answers · Revised'))}
        </div>
        <p>${t('付属の変更案が指定する音符は <code>score.clip.1/tower.g3/2</code>。順にクリップ、音型の中の音符、0から数えた反復番号です。外部のAIに依頼する場合も、範囲と操作をJSONで渡します。','The bundled request targets <code>score.clip.1/tower.g3/2</code>. The three parts identify the clip, the source note and the zero-based repeat index. External AI tools can describe the same selection and operations in JSON.')}</p>
        ${ps(String.raw`.\aya-score.exe build examples/edit-repeat.score.json original.aya
.\aya-score.exe propose original.aya examples/edit-repeat.json |
  Set-Content proposal.json -Encoding UTF8
(Get-Content proposal.json -Raw -Encoding UTF8 | ConvertFrom-Json).changes`)}
        <p>${t('変更内容を確かめたら、受け取ったレポートをそのまま渡します。<code>apply</code> は元の曲と変更範囲を再確認します。元の譜面が変わっていたら、もう一度提案を作ってください。','Review the changes, then pass the report back intact. The apply command checks the source project and selection again. If the score has changed, make and review a fresh proposal.')}</p>
        ${ps(String.raw`.\aya-score.exe apply original.aya proposal.json revised.aya`)}
        <h3>${t('別々の人が同じ譜面を直したら','Combine two edits')}</h3>
        <p>${t('一人が3回目のソを直し、もう一人が4小節目の鐘を弱くしたとします。二つの提案を <code>proposals</code> に並べて <code>merge</code> に渡すと、両方を含む案ができます。両者が同じ音符を変更していたら、その音符のIDを返して止まります。','One player changes the G in the third repeat. Another softens the bell in bar four. Put both proposals in a <code>proposals</code> array and run <code>merge</code>. If the edits touch the same note, Aya stops and names that note.')}</p>
        <p class="sources">${ref('docs/edit.md',t('二つの案をまとめる手順','Merge two proposals'))} ${ref('src/Aya/Edit/Merge.hs','Merge.hs')}</p>
        <h3>${t('印の前後だけ聴く','Hear a cue in context')}</h3>
        <p>${t('映像に合わせた別の曲で試します。<code>audition</code> で聴きたい範囲を三つ指定すると、指定した順に三つのWAVができます。最初は「Reflection」の半拍前から半拍後まで。そこまでに鳴った音の余韻も残っています。','For a different example, take a score written to picture. Give <code>audition</code> three ranges and it writes three WAV files in that order. The first spans half a beat on each side of Reflection. You can still hear the decay of earlier notes.')}</p>
        ${ps(String.raw`.\aya-score.exe build examples/conductor-picture.score.json iris.aya
.\aya-score.exe audition iris.aya examples/audition.json iris-listening`)}
        <p class="sources">${ref('docs/audition.md',t('範囲の指定','Specify a range'))} ${ref('examples/audition.json','audition.json')}</p>
        <p>${t('MCPクライアントなら、<code>aya-score mcp</code> に曲と作業先を指定して、同じ編集を依頼できます。指定した小節の前後を含めてWAVに書き出し、変更前と変更後を聴き比べられます。','An MCP client can work on the same passage. Start <code>aya-score mcp</code> with a project and a workspace, then ask for a before-and-after WAV preview that includes the notes around the edit.')}</p>
        <p class="sources">${ref('examples/edit-repeat.json')} ${ref('src/Aya/Edit.hs','Edit.hs')} ${ref('docs/edit.md',t('範囲と操作','Scope and operations'))} ${ref('docs/mcp.md','MCP')}</p>
      </div>
    </article>
  </div>

  <article class="wrap chapter" id="events">
    <div>${step('07',t('イベント','Events'))}<h2>${t('遊んだリズムを<br>曲に残す。','Let a game write<br>the rhythm.')}</h2></div>
    <div class="prose">
      <p>${t('入力するのは曲と規則と出来事の記録です。たとえば <code>recall</code> を使うと、過去の出来事の間隔を、後から別の楽器でなぞれます。','Start with a project, a set of rules and a log of events. With <code>recall</code>, an instrument can echo the time between past events later in the piece.')}</p>
      ${ps(String.raw`.\aya-score.exe build examples/perform.score.json base.aya
.\aya-score.exe perform base.aya examples/perform.rules.json examples/perform-east.events.json east.aya
.\aya-score.exe perform base.aya examples/perform.rules.json examples/perform-west.events.json west.aya`)}
      <p>${t('付属の曲「Copper Stairs」では、過去8回の <code>touch</code> の記録を使って旋律を組み立てます。16.2秒から弦が奏でるのは、東ならラ・ラ・ド・レ、西ならファ・ラ・レ・ミ。二つの曲をエディターで開けば、そのまま手直しできます。','The bundled piece Copper Stairs builds a melody from the last eight <code>touch</code> events. At 16.2 seconds the strings start A–A–C–D in the east take and F–A–D–E in the west. Open both arrangements in the editor to compare and refine them.')}</p>
      <div class="pair">
        ${track(t,'east',root,t('Copper Stairs · 東','Copper Stairs · East'))}
        ${track(t,'west',root,t('Copper Stairs · 西','Copper Stairs · West'))}
        <div class="cue" hidden>
          <button type="button" data-take="0">${t('東を14.8秒から','East from 0:14.8')}</button>
          <button type="button" data-take="1">${t('西を14.8秒から','West from 0:14.8')}</button>
        </div>
      </div>
      <p class="sources">${ref('examples/perform.rules.json')} ${ref('docs/performance.md',t('イベントと規則','Events and rules'))}</p>
      <h3 id="loop">${t('16秒のピアノを途切れずに鳴らす','Loop a piano for sixteen seconds')}</h3>
      <p>${t('「Prism」を書き出してみましょう。2行目で一周の長さとWAVの合計容量を確認し、3行目で新しいフォルダーにまとめます。','Build Prism, check the period and total WAV size on the second line, then render into a new directory on the third.')}</p>
      ${ps(String.raw`.\aya-score.exe build examples/prism.score.json prism.aya
.\aya-score.exe loop prism.aya examples/prism.loop.json
.\aya-score.exe loop prism.aya examples/prism.loop.json my-prism`)}
      <p>${t('3本の演奏を同じフレームから読みます。12秒の位置でピアノだけの演奏を20%、リズム付きの演奏を45%、全奏を35%にすると、試聴版と同じ響きになります。MCPの <code>aya_loop</code> でも同じ設定を使えます。','Read all three mixes at the same frame. At twelve seconds the preview blends 20% piano, 45% piano with rhythm and 35% full mix. Send the same request to <code>aya_loop</code> over MCP.')}</p>
      <p class="sources">${ref('examples/prism.loop.json','prism.loop.json')} ${ref('docs/loop.md',t('音量とループ位置','Levels and loop points'))} ${ref('src/Aya/Loop/Preview.hs','Preview.hs')}</p>
      <h3>${t('合唱が入ると、伴奏も変わる','When the choir comes in, the band changes too')}</h3>
      <p>${t('伴奏を A、鐘も鳴る演奏を B、そこに合唱を加えた演奏を C とします。ゲームで順に加える音は A、B−A、C−B です。合唱に反応して伴奏が少し小さくなる、その変化も C−B に入ります。','Call the band A, the band with bells B and the whole group with choir C. A game can add three files in order. Start with A, then add B−A and finally C−B. If the compressor turns the band down when the choir enters, C−B carries that change too.')}</p>
      ${ps(String.raw`.\aya-score.exe build examples/aurora.score.json song.aya
.\aya-score.exe export song.aya examples/aurora-layers.json stages`)}
      <p>${t('3本を同じ位置から走らせ、base.wav、layer-001.wav、layer-002.wav の順に音量を1にします。最後の演奏と master.wav を聴き比べてください。','Start the files in sync. Bring base.wav, layer-001.wav and layer-002.wav up to unity in that order. Compare the result with master.wav played on its own.')}</p>
      <p class="sources">${ref('examples/aurora-layers.json')} ${ref('docs/export.md',t('書き出しと再生','Export and playback'))}</p>
    </div>
  </article>
  <section class="outro"><div class="wrap">
    <h2>${t('ソースを読む。','Read the source.')}</h2>
    <p>${t('Windowsでビルドする手順と、音楽のモデル、音声処理、APIの仕様を公開しています。','Find the Windows build instructions, music model, audio implementation and local editor API on GitHub.')}</p>
    <div class="hero-links">${ref('docs/render-engine.md',t('音声処理','Render engine'))} ${ref('docs/analysis.md',t('WAV解析','WAV analysis'))} ${ref('docs/clap.md',t('CLAPでWAVを加工','Offline CLAP effects'))}</div>
    <div class="hero-links"><a href="${repository}">GitHub ${arrow}</a> ${ref('docs/INTERFACES.md','Editor API')} <a href="${musician}#start">${t('Windows版','Windows app')} →</a></div>
  </div></section>
</main>`;
}
