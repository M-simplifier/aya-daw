# Ayaの譜面JSONとWAV書き出し

譜面JSONに音符とクリップの配置を書き、`aya-score build` で `.aya` にします。たとえば4拍の音型を0拍目と4拍目に置くと、画面には同じ音型を参照する二つのクリップが並びます。「開く」で `.aya` を読み込み、音型を編集すると両方のクリップが変わります。

Windows版の配布フォルダーで PowerShell を開いて実行します。ソースからビルドした場合は `.work\bin` に実行ファイルがあります。

```powershell
(.\aya-score.exe schema | ConvertFrom-Json).example |
  ConvertTo-Json -Depth 16 | Set-Content -Encoding UTF8 .\steps.score.json
.\aya-score.exe build .\steps.score.json .\steps.aya
.\aya-score.exe inspect .\steps.aya
.\aya-score.exe render .\steps.aya .\steps.wav
```

最初のコマンドで `schema` の中にある2小節の例をUTF-8 JSONに保存します。制作画面で保存した `.aya` や付属の `.aya.json` も `inspect` と `render` に渡せます。

## 譜面に書く値

| 場所 | 必須項目 | 必要に応じて加える項目 |
| --- | --- | --- |
| 譜面 | `version: 1`、`id`、`title`、`tempo`、`bars`、`beatsPerBar`（1〜16）、`masterGain`、`tracks`、`patterns`、`clips` | `assets`、`mixer`、`conductor`、`silenceFrame` |
| トラック | `id`、`name`、`instrument`、`gain`、`pan` | `color` （`#RRGGBB`）、`patch`、`automation`、`asset` |
| 音型 | `id`、`length` | `name`、`notes`・`generator`・`motif` のいずれか、`transforms` |
| クリップ | `track`、`pattern`、`at` | `length`、`transpose`、`gain` |
| 素材 | `id`、`file` | `name` |

- 時刻の単位は四分音符1拍です。曲の先頭は0拍で、4拍子なら2小節目の先頭は4拍です。音型内の音符は `[開始拍, 長さ, 音高, 強さ]` で、音型の先頭から数えます。長さを省略したクリップは元の音型と同じ長さになります。
- 拍には小数のほか `"7/24"` のように[分数](exact-beats.md)も書けます。演奏ごとの時間は [weave](time.md) で変えられます。
- 音高はMIDI半音番号をそのまま使います。60はC4、69はA4です。基準周波数は440 Hzで、音高 `p` の周波数は `440 * 2 ** ((p - 69) / 12)` です。60.25はC4より25セント高くなります。移調も半音単位で、音符の強さとクリップの `gain` の積は0〜1です。
- 楽器は `bass`、`pad`、`bell`、`lead`、`pluck`、`kick`、`snare`、`hat`、`sample`、`wobble`、`synth`、`choir`、`bowed`、`glass`、[`piano`](instruments.md)、[`fracture`](fracture.md) です。`sample` トラックの `asset` には素材のIDを書きます。素材の `file` は譜面から見た相対パスで、元のWAVは `.aya` に埋め込まれます。
- `patch` には変えたい項目だけを書きます。たとえば `{"attack":0.02,"cutoff":2400,"delaySend":0}` です。既定値は `schema` の `patchDefaults` で確認できます。ディレイは曲のテンポで4秒以内です。
- `wobble` は `patch.wobbleRate` で四分音符1拍あたりのうねりの回数を変えます。たとえば `3` は八分三連の間隔です。[グロウルの設定例](audio-wobble.md)
- オートメーションはトラック内で指定します。たとえば `{"parameter":"cutoff","points":[[0,1200],[8,6000]]}` です。点の時刻は曲の先頭から数え、同じ拍を重ねず昇順に並べます。`gain` と `pan` も指定できます。音高のある楽器には [bend](bend.md) で滑らかな音程変化を付けられます。
- 生成規則 `generator` と変形 `transforms` は、Ayaのプロジェクトと同じ項目を使います。生成に使う既定の音階は12分割の `[0,2,3,5,7,8,10]` です。各項目は [Ayaのデータ形式](INTERFACES.md#project-json-v1) と `schema` で確認できます。
- `motif` には音高の列と拍のまとまりを書きます。同じ四音を `3+3+1+1` と `1+1+3+3` に乗せる例から試せます。[モチーフの譜面記法](motif-score.md)

曲・トラック・音型・素材のIDは、譜面全体で重複を避けます。たとえばトラックのIDが `piano` なら、そこから参照する素材のIDには `piano-wav` といった別名を使います。同じ譜面をビルドし直すと、音符とクリップにも同じIDが付きます。項目の並びを変えたときは、該当する音符やクリップの自動IDが変わることがあります。

## 結果を確認する

`build` と `inspect` は小節数、各トラック、配置を展開した音符数などをJSONで返します。曲の長さは余韻を除いたタイムラインの秒数です。`render` は余韻を含む全曲を48 kHz・24 bit・ステレオPCMのWAVにします。音声デバイスの接続や制作画面の起動は不要です。`render` のJSONには余韻込みの秒数、フレーム数、ピーク、クリップしたサンプル数が入ります。

譜面の入力は16 MiBまでです。Ayaの曲の上限はトラック64本、音型256個、クリップ2,048個、元の音符と展開後の音符それぞれ131,072音です。音型ごとの上限は変形後32,768音です。同時発音にはリリース中の音も含み、256声までです。

エラーは標準エラー出力へJSONで返します。`path`、`code`、`message` が入り、一度に表示するのは最大16件です。引数の誤りは終了コード2、ファイルや譜面の誤りは1です。`build` や `render` では明示した出力先のファイルを完成後に置き換えます。`export` や `preview` は新しいフォルダーを作ります。`master` は新しいファイル名を指定してください。

## 作った曲のミキサーや映像の同期点だけを渡す

長い譜面や埋め込んだ録音を送り直す必要はありません。最初に `inspect` で対象のトラック ID を調べます。`mixer` と `conductor` は曲だけを指定するとその項目を読み出し、設定ファイルと出力先も指定すると、そこだけを差し替えて新しい曲を作ります。差し替える項目の中で省略した値は既定値に戻ります。元の設定を残したいときは、読み出した JSON を編集して使ってください。

```powershell
.\aya-score.exe build examples\edit-repeat.score.json tower.aya
.\aya-score.exe mixer tower.aya
$mix = (.\aya-score.exe schema mixer | ConvertFrom-Json).example
$mix | ConvertTo-Json -Depth 16 | Set-Content mix.json -Encoding utf8
.\aya-score.exe mixer tower.aya mix.json limited.aya
$clock = (.\aya-score.exe schema conductor | ConvertFrom-Json).example
$clock | ConvertTo-Json -Depth 16 | Set-Content clock.json -Encoding utf8
.\aya-score.exe conductor limited.aya clock.json picture.aya
.\aya-score.exe conductor picture.aya
```

この例ではマスターにリミッターを挿し、2拍目の位置（曲頭を0拍とする）を映像の1.2秒、フレーム57,600に合わせます。`schema mixer` の `processorDefaults` には、実際に読み込める11種類のエフェクトの初期値が入っています。[接続とつまみの範囲](mixer.md)・[拍と秒の関係](conductor.md)

## 次の操作を選ぶ

`capabilities` が利用可能なコマンドと書式を返します。`schema` の後ろに `score`、`mixer`、`conductor`、`edit`、`perform`、`export`、`master`、`audition`、`weave`、`loop` のどれかを付けてください。返る JSON には機能ごとに項目の説明や例、制限があります。

- 提案だけを聴きたいときは [query、propose、preview、apply](edit.md) を使います。話し合いながら続ける場合は [MCP](mcp.md) で同じ曲に接続できます。
- ゲーム用に同じ長さの編成を揃えるには [loop](loop.md) を使います。`.\aya-score.exe loop examples/prism.aya examples/prism.loop.json` で容量と時間を確認できます。末尾に新しい出力先を付けると48 kHzステレオPCM16で書き出します。
- 出来事の時刻や強さを曲に写すには [perform](performance.md)、映像の区間やループを取り出すには [export](export.md) を使います。
- 旋律と環境音を別々の WAV にして [analyze](analysis.md) に渡すと、音の重なる時刻と帯域を探せます。信頼できる外部エフェクトは [clap](clap.md) から指定します。
