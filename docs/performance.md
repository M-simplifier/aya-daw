# 八つの動きを曲の最後で歌わせる

「Copper Stairs」の冒頭で、階段に触れるたびにベルが鳴ります。16.2秒で弓の音が入ると、さっきの八音が短い旋律になって聞こえます。32.2秒からは同じ八回の動きを合唱にも渡します。弓が高い音を選ぶほど合唱は低い音を選び、3分の1拍遅れて答えます。

[東の階段](../examples/perform-east.events.json)を通ると旋律は「ラ、ラ、ド、レ」、[西の階段](../examples/perform-west.events.json)では「ファ、ラ、レ、ミ」で始まります。[譜面](../examples/perform.score.json)と[編曲の規則](../examples/perform.rules.json)は共通です。

## 二つの演奏を聴き比べる

Windows版のフォルダーで PowerShell を開き、次を実行します。作った `east.aya` と `west.aya` は制作画面の「開く」から読み込めます。

```powershell
.\aya-score.exe build .\examples\perform.score.json stairs.aya
$east = .\aya-score.exe perform stairs.aya .\examples\perform.rules.json .\examples\perform-east.events.json east.aya | ConvertFrom-Json
$west = .\aya-score.exe perform stairs.aya .\examples\perform.rules.json .\examples\perform-west.events.json west.aya | ConvertFrom-Json
.\aya-score.exe render east.aya east.wav
.\aya-score.exe render west.aya west.wav
$east.report.notes | Where-Object rule -eq song | Select-Object -First 8 frame,pitch,sourceIndex,triggerIndex
```

まず15秒から聴いてみてください。15.2秒の落下音が右に来るか左に来るか。その直後の旋律は何拍待って三音目に進むか。東のデータをコピーして、最初の `touch` の `value` を `0.5` から `0.03` に変え、同じ `stairs.aya` にもう一度 `perform` を使ってみましょう。冒頭のベルと終盤の弓はラからレに下がり、合唱はレからラに上がります。次は二つ目の `touch` を6拍から7拍にずらすと、最初の二音の間が広がります。

生成された音符は通常の音型に入っています。最後の一音だけ直したいときは、書き出した曲を開き、該当する音型でその音を動かして保存します。別の演奏を作るときは元の曲を使います。`perform` は入力の曲に声部を加えるので、生成済みの曲を渡すと前の演奏も残ります。

## 自分のゲームや身振りを使う

ゲームでの出来事、鍵盤を押した強さ、映像の編集点などを、再生開始を0とした一つの記録にまとめます。`perform` が読むのは記録済みのJSONです。機器の入力を録る部分はゲームや収録側で用意します。

```json
{
  "version": 1,
  "events": [
    {"name":"touch","frame":57600,"value":0.5,"pan":-1},
    {"name":"touch","second":1.7,"value":0.8,"pan":1},
    {"name":"sing","beat":8},
    {"name":"stop","marker":"black"}
  ]
}
```

`name` は任意の出来事の名前です。時刻は `frame`（48 kHzの整数）、`second`（秒）、`beat`（四分音符1拍）、`marker`（曲に登録したマーカー名）の一つを選びます。秒と拍は `"1/3"` のような分数も使えます。`value` は0〜1で省略時は1です。`pan` は左端が−1、中央が0、右端が1です。

この記録に次の規則を合わせると、`stairs.aya` のベルが二度鳴り、同じ二音を8拍目から弓が弾きます。

```json
{
  "version": 1,
  "rules": [
    {"id":"steps","on":"touch","track":"rung","pattern":"stairs","pick":"value"},
    {"id":"answer","on":"sing","track":"mouth","pattern":"stairs","pick":"value",
     "pan":0,"gain":[0.65,1],"recall":{"from":"touch","limit":8,"fitBeats":4}}
  ],
  "silenceOn": "stop"
}
```

`id` は規則ごとに違う名前にします。`on` はきっかけ、`track` は音色を借りるトラックのID、`pattern` は素材にする音型のIDです。生成規則や変形を反映した音型を読みます。特定のクリップに加えた個別編集や移調は含みません。

| 音の選び方 | 起きること |
| --- | --- |
| `"pick":"phrase"` または省略 | 先頭の休符も含めて音型全体を一度鳴らします。 |
| `"pick":"value"` | 音型を発音時刻ごとにまとめ、`value` の範囲を等分して一組を選びます。0なら最初、1なら最後です。同時に鳴る和音はまとめて残ります。 |
| `"pick":"cycle"` | 一組ずつ順に進み、最後まで来たら先頭に戻ります。`recall` の場合は呼び出すたびに先頭から始めます。 |

`delayBeats` は鳴り始めまでの待ち時間です。0〜4,096拍で、分数も使えます。次の四項目は定数か `[valueが0のときの値, valueが1のときの値]` を指定し、途中は直線で補間します。たとえば `"transpose":[-12,0]` に `value:0.5` を渡すと6半音下がります。

| 項目 | 範囲 | 省略時 |
| --- | --- | --- |
| `transpose` | −96〜96半音。小数も可 | 0 |
| `gain` | 0〜2。音符の強さに掛けた結果は0〜1 | 1 |
| `stretch` | 1/16〜16倍。音型内の時刻と音の長さに掛かる | 1 |
| `pan` | −1〜1 | 各出来事の `pan`。それもなければ元トラックの固定値 |

規則と定位の組ごとにトラックを一つ加えます。音色、素材、ミュート、ソロ、ミキサーの送り先、定位以外のオートメーションも引き継ぎます。定位が連続的に変わる記録で64トラックを超えるときは、規則の `pan` を固定するか、入力の定位を数段階にまとめます。

## 出来事の間隔を旋律に残す

`recall` は `on` の直前までに起きた `from` のうち、新しいものから `limit` 個までを読みます。まだ一度も起きていなければ休みです。時刻はフレーム順に並べ、同じフレームなら入力順に扱います。`on` と `from` が同じ名前のときも、きっかけ自身は含めません。`pick` や音の強さには、思い出した各出来事の値を使います。

`order` の既定値は `"forward"` です。`"reverse"` にすると値と時間の並びがともに逆になります。`fitBeats` は、その並びを何拍に収めるかです。たとえば間隔が0.25秒、0.5秒だった三音を5拍に収めます。最後の間隔をもう一度足して、1対2対2に分けると、きっかけから0拍、1拍、3拍の位置で鳴ります。

一般には先頭からのフレーム差を `d`、最後の発音までの差を `D`、最後の正の間隔を `g` とすると、各発音の位置は `fitBeats × d / (D + g)` 拍です。同時の発音は同じ位置に残ります。音符の長さには元の音型と `stretch` が効くので、音が次の区間まで続くこともあります。

## 何フレーム目にどの音が鳴ったか

`report.events` で記録の位置と換算したフレームを、`report.notes` で生成した音符を確認できます。`sourceIndex` は音を選んだ出来事、`triggerIndex` はそれを鳴らしたきっかけです。どちらも入力配列の先頭を0とします。`frame` は発音開始、`endFrame` は鍵を離す位置です。残響や音の立ち上がりで、実際の波形の長さやピークの位置は変わります。

`silenceOn` を指定すると、最初に一致したフレームを含めて曲全体が無音になります。直前の240フレーム（5 ms）で音を絞り、残響も切ります。元の曲にもっと早い `silenceFrame` があれば早い方が優先です。合図が欠けている場合はエラーになります。合図以降の出来事は鳴らしません。それまでの出来事から作った音符でも、開始が曲末や消音位置に届いたものは `skippedNotes` に数え、終わりだけがはみ出したものは短くします。

`aya-score schema perform` で項目と入力例を確認できます。規則は64件、出来事は32,768件、`recall.limit` は1〜256、`fitBeats` は0より大きく4,096以下です。音符は曲末で切る前の展開で131,072音までです。生成後の曲には通常の曲と同じ容量制限がかかります。

## Haskellから変形を組み合わせる

[Aya.Performance](../src/Aya/Performance.hs) の `Phrasing` は、拍を `t ↦ offset + stretch × t` で移し、音高に半音数を加え、強さに倍率を掛けます。`a <> b` は `b` を先に、`a` を後に適用します。

```haskell
import Aya.Performance
import Aya.Project
import Data.Ratio ((%))

shift = Phrasing 1 1 0 1
fast  = Phrasing 0 (1%2) 12 (1%2)
answer = applyPhrasing (shift <> fast)
```

元の音が2拍目にあるなら `shift <> fast` では2拍目、`fast <> shift` では1.5拍目です。`pick` でも選んだ和音をいったん原点に移し、強さと速さを変えてから、きっかけの位置へ移します。係数は有理数で合成し、音高と強さを最後に一度だけ `Double` にします。保存用には音符の両端を小数9桁の拍にそろえます。指定フレームを保てない場合はエラーを返します。

[TidalCyclesのパターンの重ね方](https://tidalcycles.org/docs/reference/pattern_structure/)を参考に、リズムをどちらから取るかを `pick` で選べるようにしました。[OSCの同じ束の中での実行順](https://opensoundcontrol.stanford.edu/spec-1_0.html)を参考に、同時刻の履歴を入力順で確定します。ここで扱う入力形式はAyaのJSONです。

[型と音符のテスト](../tests/performance/Main.hs)は変形の結合則、拍の移動順、同時刻の履歴、テンポの切り替え、保存後の時刻を確かめます。リポジトリで `node tests/performance/cli.mjs .work/bin/aya-score.exe` を実行すると、[東西のWAVの検査](../tests/performance/cli.mjs)で、落下音の左右の差と40.2秒以降の無音を確認できます。
