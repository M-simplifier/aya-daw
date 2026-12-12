# 3回目の最後の一音だけを変える

[Four Answers の譜面](../examples/edit-repeat.score.json)では、弦をはじく音で同じ4音を3回弾き、最後の1回はベルが1オクターブ上で答えます。3回目だけ、最後のソを少し遅らせて25セント上げてみます。ほかの15音は元のままです。音型の生成規則もベルとの共有も残ります。

**With AI** で「トラック内の範囲」を選び、Signal の開始拍を 8、終了拍を 12 にすると、3小節目の4音を確認できます。「最後の音だけ、8分の1拍ためて25セント高く。長さは半拍、強さは0.65」と書いて「依頼と譜面をコピー」を押します。提案を頼む相手に送る前に、コピーした内容を確認できます。Aya が自動で外部に送ることはありません。

返ってきた JSON を貼って「差分を表示」を押します。最後の音の開始拍が 11 から 11.125 に、音高が 67 から 67.25 に変わっているか見てください。A と B で前後を含めて聴き比べ、「この提案を採用」か「採用せず閉じる」を選びます。「例を試す」なら、AI に依頼する前に操作を試せます。

## コマンドで同じ一音を直す

Windows 配布版のフォルダーで PowerShell を開きます。付属の[編集案](../examples/edit-repeat.json)は、最後の一音まで選んであります。まず原曲を作り、画面で開くか、コマンドで対象の音を確認します。

~~~powershell
.\aya-score.exe build .\examples\edit-repeat.score.json .\original.aya
$draft = Get-Content .\examples\edit-repeat.json -Raw -Encoding UTF8 | ConvertFrom-Json
$draft.scope | ConvertTo-Json -Depth 8 | Set-Content .\scope.json -Encoding UTF8
.\aya-score.exe query .\original.aya .\scope.json
.\aya-score.exe propose .\original.aya .\examples\edit-repeat.json |
  Set-Content .\proposal.json -Encoding UTF8
(Get-Content .\proposal.json -Raw -Encoding UTF8 | ConvertFrom-Json).changes |
  ConvertTo-Json -Depth 8
~~~

提案の `before` と `after` で比べられるのは、実際に鳴る位置まで展開した音符です。変更は1件です。`id` は前後とも `score.clip.1/tower.g3/2` で、末尾の `2` は0から数えて3回目を表します。

| 値 | 原曲 | 変更案 |
| --- | ---: | ---: |
| 開始拍 | 11 | 11.125 |
| 音高 | 67 | 67.25 |
| 長さ（拍） | 0.75 | 0.5 |
| 強さ | 0.8 | 0.65 |

採用前に、3小節目とその前後を WAV にして比べられます。出力先には新しいディレクトリを指定します。

~~~powershell
'{"mode":"range","range":{"unit":"beats","start":6,"end":14}}' |
  Set-Content .\listen.json -Encoding UTF8
.\aya-score.exe export .\original.aya .\listen.json .\take-a
.\aya-score.exe preview .\original.aya .\proposal.json .\listen.json .\take-b
~~~

採用する場合だけ、次のコマンドを実行します。原曲を手元に残し、編集後のファイルを `answer.aya` として開けます。改めて照会すると、編集した音の ID が `editedNoteIds` にも出ます。

~~~powershell
.\aya-score.exe apply .\original.aya .\proposal.json .\answer.aya
.\aya-score.exe query .\answer.aya .\scope.json
~~~

## 弦とベルの提案を一緒に聴く

同じ `original.aya` を見た二人が、Signal の最後のソを直す案と、Answer のベルを弱める案を作ったとします。二人の `propose` の結果を `proposals` に並べると、`merge` で二つの変更が入った提案を作れます。次の例は上で作った `proposal.json` を使います。

~~~powershell
'{"scope":{"trackId":"answer","start":12,"end":16},"operations":[{"op":"velocity","factor":0.8}]}' |
  Set-Content .\bell.json -Encoding UTF8
.\aya-score.exe propose .\original.aya .\bell.json |
  Set-Content .\bell-proposal.json -Encoding UTF8
$batch = @{proposals = @(
  (Get-Content .\proposal.json -Raw -Encoding UTF8 | ConvertFrom-Json)
  (Get-Content .\bell-proposal.json -Raw -Encoding UTF8 | ConvertFrom-Json)
)}
$batch | ConvertTo-Json -Depth 16 | Set-Content .\combine.json -Encoding UTF8
.\aya-score.exe merge .\original.aya .\combine.json |
  Set-Content .\combined.json -Encoding UTF8
.\aya-score.exe preview .\original.aya .\combined.json .\listen.json .\both
.\aya-score.exe apply .\original.aya .\combined.json .\duet.aya
~~~

合成に渡せるのは、同じ原曲から作った `propose` の結果か、その中の `request` です。案が変えた音符の ID が別々なら、同じ小節や同じクリップの案も一緒に使えます。同じオートメーションに手を入れたときは、変更区間が重ならず、境界の制御点を一つにできる案を合成できます。

同じ音符を変更する案が二つあると `merge-note-conflict` が出ます。メッセージには二つの案の番号と音符の ID が入ります。別々に挿入した音が同じクリップで同じ仮 ID を使う場合も含みます。その場合は一つの `propose` に二つの挿入を書けます。同じレーンに重なる区間を書いた場合や、異なる境界が同じ音声フレームになる場合は `merge-automation-conflict` になります。最初に作った案は合計6件まで一緒に扱えます。合成済みの案も、現在の原曲から作られたものなら `proposals` に入れられます。

## 自分の曲で範囲を決める

`aya-score inspect 曲名.aya` の `trackDetails` でトラック ID を調べます。`query` に渡すファイルには `scope` の中身だけを書きます。たとえば `{"trackId":"signal","start":8,"end":12}` です。

- 曲頭を0拍、四分音符を1拍として数えます。`start` を含み、`end` で始まる音は含みません。`"startBar":3,"bars":1` でも3小節目を選べます。小節番号は1からです。
- `notes` は範囲に全体が収まる音です。`crossing` は境界をまたぐ音で、変更できません。手を入れるなら音の終わりまで含めて選び直します。
- `clipId` で一つの配置に、`noteIds` で特定の音に絞れます。`noteIds` には `notes` か `omitted` の `id` をそのまま使います。`clipId` と `noteIds` は併用できます。この二つのどちらかを指定するとオートメーションは変更できません。`noteIds` を指定した状態では挿入もできません。
- `parameter` で一つのオートメーションだけを選べます。指定できる名前と数値の範囲は、トラックと時間だけで照会したときの `automation` にあります。
- `clips` の `cycleLength` は変形後の音型の長さです。`repeatCount` は最後の途中までの反復を含み、`sharedClipCount` はその音型を使う配置の総数です。照会には WAV 本体や全曲の音符は入りません。

## 編集案の書き方

`query` が返した `scope` と `revision` をそのまま写し、`operations` を加えます。次の例では、照会した範囲の全音を少しずつ強くし、最後の音だけ短くします。`revision` には手元で得た文字列を使ってください。

~~~json
{
  "revision": "edit1-…",
  "scope": {"trackId": "signal", "start": 8, "end": 12},
  "operations": [
    {"op": "crescendo", "from": 0.7, "to": 1.2},
    {"op": "gate", "id": "score.clip.1/tower.g3/2", "factor": "2/3"}
  ]
}
~~~

操作は上から順に実行します。音符の操作に `id` を付けると、その音だけを変えます。省略すると、その時点で範囲にある全音にかかります。1件でも失敗すれば案全体を取り消します。空の `noteIds`、知らない項目、範囲を越える移動、同じ結果になるだけの案はエラーになります。

| `op` | 一緒に書く値と働き |
| --- | --- |
| `set` | `start`、`duration`、`pitch`、`velocity` のうち変更する項目 |
| `transpose`、`invert` | `semitones` 半音だけ移調、または `pivot` の音高を軸に反転 |
| `shift`、`gate` | `beats` 拍ずらす、または長さを `factor` 倍する |
| `stretch`、`reverse` | 範囲の先頭を固定して時間を `factor` 倍する、または音の長さを保って範囲内の時間を反転する |
| `quantize` | 範囲の先頭から `grid` 拍ごとの格子へ寄せる。`strength` は0〜1で、省略時は1。等距離では格子番号が偶数の側を選ぶ |
| `velocity`、`crescendo` | 強さを `factor` 倍する、または範囲の両端で指定した倍率 `from` と `to` を発音位置に応じて直線補間する |
| `delete`、`restore` | 音を消す、または個別編集を取り除く。消した音は `omitted` の ID で復元でき、挿入音を復元すると消える |
| `insert` | `start`、`duration`、`pitch`、`velocity` を指定する。音が収まる配置が複数あるときは `clipId` も指定する |
| `automation` | `parameter` と `points` で、区間内のそのレーンの制御点を置き換える |

音符の開始拍は曲頭からの位置です。拍と長さには `"1/3"` などの分数も使えます。`pitch` はクリップの移調を反映した音高で、60が中央ドです。元の音高と移調後の音高がどちらも0〜127に収まるよう指定します。`velocity` はクリップの `gain` を掛けた後の強さで、0から `min(1, gain)` までです。

オートメーションの例は `{"op":"automation","parameter":"pan","points":[{"beat":9,"value":-0.5},{"beat":11,"value":0.5}]}` です。`beat` は曲頭からの拍を小数で昇順に書きます。変えたい点は区間の両端より内側に置きます。両端には元の値を残し、前後の傾きを守ります。曲頭の値は変更できます。空の `points` で内側の点を取り除けます。

テンポが変わる区間では、再生と同じ48 kHzのフレーム位置で両端の値を計算します。保護するのは譜面と制御カーブです。発音後の減衰、残響、位相やコンプレッサーの反応は範囲外まで続くことがあります。

音の差し替えとパンの動きを同時に試すなら、[Fold and Bronze](../examples/synth-patches.score.json) から作った曲に [edit-phrase.json](../examples/edit-phrase.json) を使います。同じ曲の[一音の選択](../examples/edit-scope.json)と[4操作の案](../examples/edit-request.json)もあります。

## 提案を作り直すとき

`propose` は `revision` を省略した下書きも受け付けます。その場合は、今渡した曲を基準にします。結果には曲と範囲を示す `revision`、その値を補った `request`、変更前後の音数と `changes` が入ります。`apply` には結果の JSON 全体か、中の `request` を渡せます。前者では見えていた差分も再計算して照合します。差分が大きくて入力上限を超える場合は `request` を使います。

`revision-conflict` が出たら、新しい曲を `query` し直して編集案を確認します。別トラックの変更でも、原曲が違えば前の提案は止まります。`revision` は取り違えを検出する照合値で、署名やアクセス制御には使えません。

採用後の個別編集は `.aya` の `clips[].edits` に残ります。変更した音はその配置に固定されます。`restore` で個別編集を外すと、その時点の音型に従います。元の音を削除したり、反復回数を減らしたりして対応先が消えると `orphan-edit` が出ます。先に個別編集を解除してください。旧版の Aya はこの項目を保持できないため、編集した曲は対応版で開きます。

## 実装と検証

`aya-score schema edit` で機械から読める操作一覧を取得できます。CLI と画面は [Aya.Edit](../src/Aya/Edit.hs) の `query`、`propose`、`apply` を呼びます。`POST /api/edit/context` には `{project,scope}` を、`/api/edit/preview` と `/api/edit/apply` には `{project,proposal}` を渡します。後の二つは `{project,resolved,report}` を返します。呼び出し側が表示中の曲と照合して保存します。

`merge` は元の譜面で一案ずつ評価した編集結果を使います。先に足した音符に別の案の「全音を移調」が及ぶことを防げます。複数案をまとめたときの `beforeCount` と `afterCount` は、各案の範囲内にある音符を ID で数えます。順番やまとめ方を変えても、合成できる案の譜面とレポートは一致します。テストでは、同じクリップ内の別々の音符を選ぶ案、テンポ変更点を共有する隣接カーブ、境界が同じ音声フレームに入る反例を扱います。

- [Cycling '74 の Clip API](https://docs.cycling74.com/apiref/lom/clip/) にある、取得した音符 ID で一部だけを変更する方式を参考にしました。Aya は配置と反復回を含む ID を使い、該当音がない場合は位置を推測せずに失敗を返します。
- [RFC 6902 の逐次評価](https://www.rfc-editor.org/rfc/rfc6902.html#section-3) と [RFC 9110 の If-Match](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.1) を参考に、操作の順序と原曲の照合を決めました。Aya 独自の音楽操作と JSON 内の照合値を使います。
- [編集テスト](../tests/edit/Main.hs) は共有音型、反復、三連符の保存、テンポ変更、古い提案の拒否を含みます。`cabal test edit-tests` で実行できます。ビルドした実行ファイルは [CLI テスト](../tests/edit/cli.mjs) で検証できます。`node tests/edit/cli.mjs .work/bin/aya-score.exe` で、提案の試聴と採用後の WAV が一致するか、変更対象の音が鳴るまで原曲と一致するかを調べます。
