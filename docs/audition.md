# Ayaで聴きたい箇所をまとめてWAVにする

サビへの入り方を聴いたあと、イントロに戻って最初の音を確かめる。`aya-score audition` に聴きたい範囲を並べると、指定した順に短いWAVができます。途中から聴いても、その位置までに鳴った音やリバーブが残ります。出力の音声サンプルは、曲全体を `aya-score render` で書き出して同じ範囲を切り出したものと一致します。

## 同梱の曲で試す

```text
aya-score build examples/conductor-picture.score.json iris.aya
aya-score audition iris.aya examples/audition.json iris-listening
```

新しい `iris-listening` フォルダの `window-001.wav` では、合図 **Reflection** の半拍前から半拍後まで聴けます。`window-002.wav` は **Iris opens** の直前から、`window-003.wav` は曲の冒頭から始まります。各ファイルは48 kHz・ステレオ・24 bit PCMです。

## 聴く範囲を指定する

`windows` の各要素に `start` と `end` を書きます。任意の `label` はファイルの対応を確認するために使えます。同じ範囲を何度入れても、入力の順番で一件ずつ書き出します。曲頭が0で、終点のフレームはWAVに含みません。

| 指定 | 例 | 意味 |
| --- | --- | --- |
| 秒 | `{"unit":"seconds","value":1.25}` | 曲頭から1.25秒 |
| 拍 | `{"unit":"beats","value":"7/3"}` | 曲頭から四分音符7/3拍。テンポ変更と映像への同期点を反映します |
| フレーム | `{"unit":"frames","value":57600}` | 曲頭から数えて57,600番目のフレーム。左右のサンプルを一組にした単位です |
| 合図 | `{"unit":"cue","name":"Reflection"}` | プロジェクトの同名マーカー |
| 合図の前後 | `{"unit":"cue","name":"Reflection","offset":{"unit":"beats","value":"-1/2"}}` | マーカーの半拍前。`offset` に `seconds` や `frames` も指定できます |

マーカー名は `aya-score conductor iris.aya` で確認できます。秒と拍は小数または `"1/3"` のような分数で指定できます。拍や秒のオフセットは、合図の拍または秒に足してから、最も近いフレームへ一度だけ丸めます。ちょうど中間なら偶数のフレームを選びます。フレームのオフセットは、丸めた合図のフレームに整数を足します。

`aya-score schema audition` はリクエストのJSON Schemaを返します。CLI は1 MiBまでのリクエストを読み、512区間、WAV合計4 GiBまでを一度に受け付けます。`end` は残響を含む全曲レンダーの末尾まで指定できます。範囲やマーカー名に誤りがあれば、標準エラーに `windows[0].start` などの位置を含むJSONを返します。全件成功すると新しい出力フォルダに結果がそろいます。

## 次に聴くファイルを選ぶ

成功時の標準出力と `manifest.json` に同じJSONが入ります。`windows` の `file` は出力フォルダからの相対パスです。`index` は0からの通し番号で、`startFrame` と `endFrame` は曲頭からの位置です。各区間の `peak` と `clippedSamples` は、PCMへ量子化する直前のマスター信号から測ります。音量を変えずに書き出すので、複数の区間の大きさをそのまま聴き比べられます。

別テイクも同じ合図で聴くなら、同じリクエストをそれぞれの `.aya` に渡し、出力先だけ変えます。たとえば、各フォルダの `window-001.wav` を並べれば、**Reflection** の前後だけすぐに往復できます。

`stats.emittedFrames` はWAVへ書いたフレーム数の合計です。`replayedFrames` は曲頭や保存した状態から区間へ向かう間に処理したフレーム数です。`checkpointRestores` は保存した状態へ戻った回数、`checkpointBytes` は実行中に保持したチェックポイントのデータ容量です。聴く順番が決まっていなければ、手前から順に並べると巻き戻しの処理を省けます。
