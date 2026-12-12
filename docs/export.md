# Ayaで曲・ステム・ループをWAVに書き出す

ゲームで場面に合わせて伴奏や旋律の音量を変えたいときは、同じ曲から各トラックのWAVを作り、すべてのファイルを同じフレームから再生します。`aya-score export` はマスター、各トラック、バスを一度にレンダーし、曲中の位置を `manifest.json` に記録します。書き出しは48 kHzのステレオです。

## 付属の曲で試す

リポジトリのルートで、ビルドした `aya-score` を使います。各コマンドの最後に、新しい出力フォルダーを指定します。

```powershell
aya-score export examples/glass-tides.aya.json examples/export-stems.json glass-tides-stems
aya-score export examples/glass-tides.aya.json examples/export-preview.json glass-tides-preview
aya-score export examples/glass-tides.aya.json examples/export-loop.json glass-tides-loop
```

最初のコマンドで全曲の `master.wav` とトラック別のWAVが揃います。2つ目は16拍目から24拍目までを前0.1秒、後0.2秒の音と一緒に試聴できます。3つ目は16拍目から32拍目までを繰り返す素材を作ります。どのトラックかは `manifest.json` の `files` にある `target.id` と `label` で確認できます。`track-001.wav`、`bus-001.wav` などの番号は、それぞれプロジェクト内の並び順です。

## 欲しい範囲と音を選ぶ

| 欲しいWAV | リクエストで指定する値 |
| --- | --- |
| 余韻を含めた全曲 | `"mode": "project"`。空のリクエスト `{}` で24-bit PCMのマスターを書き出せます。 |
| 試聴や映像に合わせた区間 | `"mode": "range"` と `range`。周辺の音も収めるときは `context.beforeFrames`、`context.afterFrames` を加えます。曲の先頭やレンダーの終端にかかる分は詰めます。 |
| ぴったり同じ長さで繰り返す素材 | `"mode": "loop"` と `range`。プロジェクトでループを有効にしていれば、その範囲を使って `range` を省略できます。 |

`range` には `unit`、`start`、`end` を書きます。`unit` が `beats` のときは曲の先頭から数えた四分音符の拍で、テンポマップと映像同期点を反映します。`seconds` は秒、`frames` は整数の音声フレームです。拍と秒には小数のほか、`"7/6"` のような分数を使えます。フレームへ丸めるときは最も近い整数を選び、同じ距離なら偶数を選びます。範囲に始点のフレームは入り、終点のフレームの直前まで出力します。

`targets` には、次のうち必要なものを並べます。

- `{"kind":"master"}` はマスターの処理とゲインを通ったミックスです。
- `{"kind":"track","id":"harmony"}` は指定トラックです。トラックの音色、インサート、パン、音量の結果を、バスへ送る手前から取ります。
- `{"kind":"bus","id":"room"}` は指定バスです。トラックやバスから届いた音を処理し、次の送り先に渡す手前から取ります。
- `{"kind":"tracks"}` と `{"kind":"buses"}` はトラック全体とバス全体を選びます。マスターや個別のステムと組み合わせられます。

マスターと各ステムは同じミキサーの状態から同時に取り出します。共有の残響だけをゲームで調整したい場合は、そのバスのWAVも選びます。バスに入ったトラックと、そのバスの出力を両方足すと、同じ信号が重なる経路があります。プロジェクトのミックスをそのまま使うときは `master.wav` を使います。

区間の途中から切り出しても、イントロから引き継いだディレイや発音中の音が入ります。レンダーは曲の先頭から状態を進め、指定したフレームだけをファイルに書きます。終盤だけ切り出す場合も、その手前までの計算時間がかかります。直前のイベントが後の選択範囲にも聞こえる挙動は、Cubaseの区間書き出しでも説明されています。[Steinbergの区間書き出しの説明](https://www.steinberg.help/r/cubase-pro/15.0/en/cubase_nuendo/topics/export_audio_mixdown/export_audio_mixdown_to_audio_files_mixing_down_t.html)

## マーカーを映像やゲームに渡す

プロジェクトのマーカーに加え、今回のWAVだけに必要な合図を `markers` で渡せます。たとえば1.2秒に合図を置くなら `{"id":"door","time":{"unit":"seconds","value":1.2}}` を加えます。

- `frame` は曲の先頭から数えた位置です。1.2秒なら57,600フレームです。`offsetFrame` はWAVの先頭から数える位置です。周辺の音を付けた試聴では、`selection.startOffsetFrame` が選択範囲の開始を示します。
- `inFile` が `true` のマーカーは、`cueId` と同じ番号でWAVの `cue ` チャンクにも入ります。名前はJSONにあります。WAVの外や終端のマーカーも、曲中の位置を参照できるようJSONに載ります。
- ループWAVには `smpl` チャンクが入ります。たとえば10,000フレームのWAVなら、JSON上の折り返し点は10,000、WAVに記録する最後の再生フレームは9,999です。`smpl` の終点を再生に含める仕様に従います。[Multimedia Data Standards Updateの `smpl` 仕様](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/Docs/RIFFNEW.pdf#page=18)

Unreal EngineのWaveform Editorをはじめ、`cue ` と `smpl` を取り込めるツールがあります。ゲーム側でメタデータを直接使うときは、`manifest.json` のフレーム値で位置を渡せます。[Unreal EngineのWAVマーカーとループの扱い](https://dev.epicgames.com/documentation/en-us/unreal-engine/waveform-editor-quick-start-in-unreal-engine)

## ループの境目と音量を確認する

ループ末尾の残響やリリースを残すには `loopTail.frames` を指定します。ループより後に始まる音符を除き、直前まで鳴っていた音は楽譜上の終端でリリースします。終端から先の出力をフレーム順にループ先頭へ重ね、余韻が一周分より長ければ次の周回へも重ねます。長さを省略すると、ループ終端をまたぐ音符の長さとエンジンの見積もる余韻から算出します。`fadeFrames` は重ねる余韻の最後の線形フェードで、省略時は最大50ミリ秒です。折り返す余韻を使わずに区間を繰り返す場合は `frames` を0にします。

折り返し直前の音が先頭の音と大きく異なる場合、余韻を重ねてもクリックが残ることがあります。`files[].seamStep` に各チャンネルの最終フレームと最初のフレームの差が出ます。周期を短くすると、重ねた余韻で音量が上がることもあります。前の区間から持ち越した音や、非線形のエフェクトを通った音の重なりは、同じフレーズを繰り返し演奏した場合のエフェクトの応答と異なることがあります。

| `format` | WAVの形式と出力時の音量 |
| --- | --- |
| `pcm16` | 16-bit PCM。フルスケールを超えたサンプルは端の値に収めます。 |
| `pcm24` | 24-bit PCM。既定値。フルスケールを超えたサンプルは端の値に収めます。 |
| `float32` | 32-bit IEEE浮動小数点。フルスケールを超えた値を保持し、後工程でゲインを調整できます。 |

`samplePeak` はWAVの形式に変換する前の最大絶対値です。`overFullScaleSamples` は絶対値が1を超えたサンプル数で、左右を個別に数えます。整数PCMでは同じ数が `clippedSamples` に入り、浮動小数点出力では `clippedSamples` は0です。余韻を足した後に測ります。音量の自動調整とディザは現在省略し、整数PCMを決まった手順で量子化します。値はサンプルピークで、再生時の補間ピークとラウドネスは別途測る必要があります。32-bit浮動小数点WAVには長さをフレームで示す `fact` チャンクも入ります。[IBM・MicrosoftのWAVE仕様](https://tactilemedia.com/info/MCI_Control_Info.html)

各WAVはRIFFの約4 GiBの上限までです。曲を短い区間に分けると、上限を超える曲でも区間ごとに書き出せます。書き出し先と同じ場所でWAVとJSONを完成させてから、出力フォルダーを公開します。既存のフォルダーを使う指定はエラーになります。

## 開発時に確認したこと

`cabal test export-tests` は、テンポの変わる曲を使い、全曲と区間のWAVをフレームごとに比較します。ループは数周分の余韻を別に足して照合し、終端ちょうどに始まる音符が混ざらないことを確認します。WAV内のマーカーとJSONの位置、24-bit PCMの互換性、同じ出力先への同時書き出しも検査します。

付属の Glass Tides は3つのリクエストから得たWAV 12本を FFmpeg 7.1 でデコードできました。全曲マスターの4,669,068フレームは、Aya v0.2.0 の `render` で取り出した24-bit PCMとバイト単位で一致しました。
