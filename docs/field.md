# 水滴から波打ち際まで、Ayaで環境音を作る

[軒から落ちる一滴](../examples/field/drop.json)を鳴らしてみます。配布フォルダーの PowerShell で次のコマンドを実行し、できた `drop.wav` を聴いてください。ソースからビルドしたときは、実行ファイルの場所を `.\.work\bin\aya-score.exe` に読み替えます。

```powershell
.\aya-score.exe field render .\examples\field\drop.json .\drop.wav
```

0.41秒で左から「ぽたっ」と聞こえます。`drop.json` の `pan` を `-0.56` から `0.56` に変えて書き出すと、今度は同じ一滴が右に落ちます。`id` も変えると、泡の大きさや、あとから跳ねる小さな滴の並びまで変わります。音の材料はすべてHaskellで合成します。出力は48 kHz、24 bit PCMのステレオWAVです。

## 二度目の波を息に変える

[second-swell.json](../examples/field/second-swell.json)には12秒の音が入っています。約1.55秒と5.35秒で波が崩れます。二度目の波が引くにつれて泡の音が細くなり、6秒台で息が近づき、7.55秒あたりでレの響きが残ります。

```powershell
.\aya-score.exe field render .\examples\field\second-swell.json .\swell.wav
.\aya-score.exe field render .\examples\field\second-swell.json .\sea.wav water
.\aya-score.exe field render .\examples\field\second-swell.json .\air.wav breath
.\aya-score.exe field render .\examples\field\second-swell.json .\reed.wav d
```

末尾の名前は `group` です。指定したグループだけを書き出しても、先頭の無音を含めて12秒のままです。`sea.wav` と `air.wav` を0秒にそろえれば、レを自分の楽器で弾けます。Ayaの `sample` トラックで元の速さのまま鳴らすには、標準の調律で音高を60にします。

[冬の風](../examples/field/winter.json)では、8秒の突風に続いて左奥で木がきしみます。`snow-pine` の `hz` が約104 Hzから156 Hzへ持ち上がり、短い枝の音が重なります。

## 『雨の向こうの汀』の足音を一歩だけ遅らせる

80秒の[環境音の原稿](../examples/field/shore.json)と、三つのWAVを重ねる[譜面](../examples/field/shore.score.json)を使います。下の手順では `shore` フォルダーに作業用の原稿を置きます。既に編集した原稿があるときは最初のコピーを省きます。

```powershell
New-Item -ItemType Directory -Force .\shore
Copy-Item .\examples\field\shore.json, .\examples\field\shore.score.json .\shore
foreach ($group in 'weather','channel','near') {
    .\aya-score.exe field render .\shore\shore.json ".\shore\shore-$group.wav" $group
    if ($LASTEXITCODE -ne 0) { throw "field render failed ($group)" }
}
.\aya-score.exe build .\shore\shore.score.json .\shore\water.aya
.\aya-score.exe render .\shore\water.aya .\shore\water.wav
```

`water.aya` をAyaで開くと、雨と風が `weather`、小川と海が `channel`、足音や手前の飛沫が `near` のトラックに分かれています。合図は8か所です。たとえば24.01秒で浅瀬に足が入り、次の一歩が24.957秒に続きます。

二歩目を少しためてみます。`shore\shore.json` の `ankle-2` だけ、`at` を `24.957` から `25.18` に変えます。次の2行で近くの音だけを作り直し、新しいプロジェクトを作ります。`weather` と `channel` のWAVはそのまま使えます。

```powershell
.\aya-score.exe field render .\shore\shore.json .\shore\shore-near.wav near
.\aya-score.exe build .\shore\shore.score.json .\shore\later.aya
```

`.aya` にはWAVが埋め込まれます。以前の `water.aya` は以前のタイミングで鳴ります。画面でミックスを変更した場合はその版を別に保存してください。`build` は渡した譜面から新規に組み立てます。録音の代わりに素材を合成する処理はオフラインで行い、プロジェクトを再生するたびに作り直す処理はありません。

## 時刻と音色の指定

```json
{
  "seconds": 6, "seed": 17, "gain": 0.8,
  "gestures": [
    {"id":"surf","group":"water","source":"breaker","at":1,"seconds":5,
     "pan":[[0,-0.65],[2,0.1],[5,0.8]],
     "distance":[[0,9],[2,0.7],[5,6]],"brightness":0.8}
  ]
}
```

この波は場面の1秒目に始まります。`pan` と `distance` の時刻は**音が始まってからの秒数**です。両方の2秒目は、場面の3秒目に当たります。点の間を両端で傾きがゼロになる三次曲線でつなぎ、最初の点より前と最後の点より後は端の値を保ちます。一定の値なら `"pan":0.1` のように数だけ書けます。

場面には `seconds`（0.01〜120秒）、`seed`（符号なし64ビット整数）、`gestures`（1〜256個）が必要です。全体の `gain` は0〜8、初期値は1です。全ての音の長さの合計は600秒まで、入力はUTF-8で4 MiBまでです。音の始まりと終わりをそれぞれ48 kHzのフレームに丸め、余韻も指定した区間に収めます。

| 各音の項目 | 指定 |
| --- | --- |
| `id`、`source`、`seconds` | 必須。場面内で一意の名前、下表の音源、長さ。0.01秒以上、場面の終わりまで |
| `at`、`group` | 開始秒は既定で0、グループ名は既定で `id` と同じ。名前は1〜96文字 |
| `gain` | 0〜4、初期値1。音量の倍率 |
| `pan` | −1が左、0が中央、1が右。初期値0 |
| `distance` | 0.1〜100、初期値1。メートルを目安とした距離。遠ざかると高音と音量が下がり、反射音の割合が増える |
| `activity` | 0〜2、初期値1。水粒の密度や風の強さ。`resonance` は1を超えると揺れが増える |
| `width` | 0〜1、初期値0.75。個々の粒や風の流れを左右に散らす幅 |
| `brightness` | 0〜1、初期値0.5。しぶきの明るさや共鳴の倍音の強さ |
| `hz` | `resonance` に必須。40〜4000 Hz |

`gain`、`pan`、`distance`、`activity`、`hz` には2〜256個の点を時刻の昇順で指定できます。同時刻の重複は使えません。

| `source` | 鳴るもの |
| --- | --- |
| `drop` | 着水、少し遅れて鳴る泡、跳ね返った細かな滴 |
| `brook` | 石の間にたまった空気が細かく分かれていく流れ |
| `breaker` | 一波。長さの約3割で崩れ、泡が押し寄せ、引き波に小石が混じる |
| `rain` | 広がる雨、屋根や葉に当たる粒と水面の泡 |
| `wind` | 低い風圧と、風速につれて高さが揺れる風切り音 |
| `wade`、`shingle` | 浅瀬を踏む一歩と、小石を踏んで蹴る一歩 |
| `breath` | 空気の通り道が狭まっていく無声音 |
| `resonance` | 高さを指定できる共鳴。途中で音高を動かしても位相がつながる |

`field render` はピークが1を超えた場合、WAVを書き換えず、全体の `gain` の目安を返します。複数のグループを同じ比率で混ぜるには、全体の `gain` を決めてから各グループを書き出してください。別々の24 bit量子化による丸めの差や、Ayaのサンプルトラックのフィルター、パン、マスター音量で、直接書いたWAVとプロジェクトの音は変わります。

## Haskellから合成する

```haskell
{-# LANGUAGE OverloadedStrings #-}
import Aya.Field
import qualified Data.Vector.Storable as V

water :: Either [FieldProblem] (V.Vector Float)
water = renderField <$> prepareField (Scene 6 17 0.8 [wave])
  where
    wave = (gesture "surf" Breaker 1 5)
      { group = "water", pan = Path [(0,-0.65),(2,0.1),(5,0.8)]
      , distance = Path [(0,9),(2,0.7),(5,6)], brightness = 0.8 }
```

`prepareField` が入力を調べ、検査済みの `Plan` を作ります。`selectGroup` は同じ時計と乱数の種でグループを取り出します。`renderField` の結果は左、右、左、右の順の `Float` で、長さは `2 * fieldFrames plan` です。1を超える値もそのまま残すため、別の信号と足してから音量を決められます。計算中の変更は `ST` の中に閉じています。乱数は場面の `seed` と各音の `id`、その中の粒の番号から決まります。同じビルドで同じ原稿から再現でき、前の音を消しても次の音の乱数列はずれません。

泡の大きさと減衰、上昇する音高は [van den Doel, Physically-based Models for Liquid Sounds, 第3–4節](https://persianney.com/kvdoelcsubc/publications/tap05.pdf) を参考にしました。雨の衝撃と、その一部に続く泡を分ける考え方は [Liu, Cheng & Tong, Physically-based Statistical Simulation of Rain Sound, 第4節](https://haonancheng.cn/attaches/2019%20SIGGRAPH.pdf) に基づきます。粒の分布、木や石の響き、風の帯域、距離による減衰と反射は聴いて調整した近似です。音圧や伝搬時間の測定、流体の数値解析には使えません。
