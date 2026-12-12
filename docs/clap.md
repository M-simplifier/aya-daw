# CLAPエフェクトをステムにかける

Ayaでトラックを書き出したあと、Windows x64版の `aya-score clap` で手元のCLAPエフェクトをかけられます。入力はステレオWAVで、処理した音は別のWAVに書き出します。48 kHzのステムなら先頭の位置を揃えたまま、変えたいトラックだけを差し替えられます。

## 使うプラグインを選ぶ

配布元とファイルを確認できるWindows x64用の `.clap` を用意し、そのファイルをコマンドに直接渡します。ライブラリーを開く `list` や `probe` でも提供元のコードが実行されます。プラグインは別プロセスで起動し、実行中のユーザーと同じ権限で動きます。信頼できるプラグインと状態ファイルを使ってください。

以下はPowerShellで、Ayaのリポジトリ直下から実行する例です。`$plugin` を使うファイルに、`$effect` を `list` が返す `plugins[].id` のうち使いたいIDに置き換えます。ファクトリーによっては、ひとつの `.clap` に複数のエフェクトが入っています。

```powershell
$plugin = 'C:\Audio\MyEffect.clap'
aya-score clap list $plugin
$effect = 'com.vendor.effect-id'
aya-score clap probe $plugin $effect
aya-score export examples/glass-tides.aya.json examples/export-stems.json dry-stems
aya-score clap apply $plugin $effect dry-stems/track-001.wav wet-track-001.wav
```

`probe` の `inputs` と `outputs` にポートの構成が出ます。適用先はステレオ入力がひとつ、ステレオ出力がひとつの構成です。`stereoEffect` がその条件、`requiresRealtime` がリアルタイム処理の必須性を示します。`parameters` には設定に使う数値ID、範囲、現在値、表示文字列が入ります。音の元になったトラック名はステムの `manifest.json` で確認できます。[ステムの書き出し](export.md)

## 設定と余韻を残す

`--param ID=VALUE` にはCLAPのプレーン値を渡します。たとえば `probe` にIDが17、最小値が0、最大値が4と出たパラメーターを2にするときは `--param 17=2` です。複数の項目はオプションを繰り返します。`stepped` の項目には整数を渡します。`readOnly` の項目は値の確認に使います。既定の設定から変えた値は、プラグインが状態保存に対応していればファイルにできます。[CLAPのパラメーター仕様](https://github.com/free-audio/clap/blob/195b42a004144fab0b3cf95e9c067187d15365b7/include/clap/ext/params.h)

```powershell
aya-score clap save-state $plugin $effect effect.state --param 17=2
aya-score clap apply $plugin $effect dry-stems/track-001.wav wet-with-tail.wav --state-in effect.state --tail-frames 48000
```

状態ファイルにはプラグインが書いたデータが入ります。同じID、同じバージョンのプラグインで使ってください。`--state-in` と `--param` を同時に渡すと、状態を読み込んでからパラメーターを設定します。`probe --state-in effect.state` で、保存した値を読み戻せます。[CLAPの状態保存仕様](https://github.com/free-audio/clap/blob/195b42a004144fab0b3cf95e9c067187d15365b7/include/clap/ext/state.h)

出力のフレーム数は、入力と `--tail-frames` の合計です。48 kHzで48,000フレームを渡すと末尾に1秒加わり、その間は無音をエフェクトに入力します。長さを省略すると入力と同じフレーム数になります。`audio.latencyFrames` が示す遅延分だけ余計に処理して先頭から取り除きます。`audio.reportedTailFrames` はプラグインの申告値です。CLAP仕様では2,147,483,647以上が無限の余韻を表すため、実際に残す長さは `--tail-frames` で指定します。[CLAPの遅延仕様](https://github.com/free-audio/clap/blob/195b42a004144fab0b3cf95e9c067187d15365b7/include/clap/ext/latency.h) · [余韻の仕様](https://github.com/free-audio/clap/blob/195b42a004144fab0b3cf95e9c067187d15365b7/include/clap/ext/tail.h)

既定の出力は32-bit浮動小数点WAVで、フルスケールを超えた値を保持します。`--pcm24` を選ぶと24-bit整数WAVになり、表現できる範囲を超えた値は端の値に収めます。成功時のJSONには、変換前のピーク `audio.peak`、絶対値が1を超えた左右のサンプルの合計 `audio.overFullScaleSamples`、整数出力で端の値に収めた数 `audio.clippedSamples` が入ります。書き出すWAVでは音声と再生形式を記録します。元のステムのマーカーやループ位置を引き続き使うときは、書き出し時の `manifest.json` を参照してください。

## 対応範囲とエラー

- 読み込めるのはAyaが扱うRIFFステレオWAVです。PCM 8・16・24・32 bitとIEEE float 32・64 bitが対象で、入力のサンプルレートで処理します。デコード後の上限は12,582,912ステレオフレームで、48 kHzなら約4分22秒です。より長い曲は必要な範囲を指定して書き出せます。[区間を書き出す](export.md#欲しい範囲と音を選ぶ)
- ホストは32-bit音声を最大1,024フレームずつ渡し、オフラインモードに対応するプラグインにはそのモードを指定します。一定のポート構成と遅延で行うバウンスです。対応する操作はパラメーターの初期設定と状態読込で、CLAPのトランスポート情報、MIDI、GUI、追加ポートを要求する操作は対象外です。[CLAPの処理仕様](https://github.com/free-audio/clap/blob/195b42a004144fab0b3cf95e9c067187d15365b7/include/clap/process.h) · [レンダーモードの仕様](https://github.com/free-audio/clap/blob/195b42a004144fab0b3cf95e9c067187d15365b7/include/clap/ext/render.h)
- `--timeout` は1〜3,600秒で、既定は120秒です。遅延補正は最大10秒、余韻は最大3,840,000フレーム、状態は最大16 MiBまでです。処理エラー、非有限の音声値、子プロセスの終了や時間切れはCLIのエラーとして返ります。出力ファイル名には新しいパスを指定してください。子プロセスが処理と終了を完了してから、完成したファイルを出力先へ移します。
- ライブラリーを開く入口は `aya-score clap` に渡したファイルパスです。Win32のロード時はライブラリーの置き場所とWindowsのシステムディレクトリーを依存DLLの検索先に指定しています。配布物にはAyaのホストコードとライセンス表示を収録します。利用するエフェクトは、各提供元の条件に従って用意してください。[Win32の読み込み仕様](https://learn.microsoft.com/windows/win32/api/libloaderapi/nf-libloaderapi-loadlibraryexw) · [CLAPヘッダーの出所とライセンス](../plugins/vendor/clap/NOTICE.md)

## 自作のエフェクトで実行を確かめる

リポジトリのテストには、3フレーム遅れた音と、さらに5フレーム後の弱い反復音を返す小さなCLAPライブラリーのソースがあります。GHC付属のMinGW Clangで一時フォルダーにビルドし、実際の `aya-score` に渡します。テストは44.1 kHzで左右の出力と遅延補正を照合します。パラメーターと状態の再読込、時間切れや処理エラーで終了したときの出力も検査します。

```powershell
$ghcRoot = Split-Path (ghc --print-libdir) -Parent
node tests/clap/run.mjs "C:\build\aya-score.exe" "$ghcRoot\mingw\bin\clang.exe"
```
