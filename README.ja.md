# Aya

[二台のピアノを聴き比べる](https://m-simplifier.github.io/aya-daw/) · [Windows 版を入手](https://github.com/M-simplifier/aya-daw/releases/latest/download/Aya-Windows-x64.zip) · [English](README.md) · [0.5.0 の変更点](docs/releases/v0.5.0.md)

**三度出てくる旋律の、三度目だけを変える。**

Aya は、音符も、音符を生む規則も、演奏するたびに変わる一音も、一つの曲に書き込める音楽制作ソフトです。画面で音符を動かしても、AI と一緒に譜面を直しても、同じ Haskell の音源で聴けます。

[![制作画面で開いた AURORA](https://m-simplifier.github.io/aya-daw/assets/aya-studio.jpg)](https://m-simplifier.github.io/aya-daw/)

## 曲を止めずに編成を変える

[新曲「Prism」を聴く](https://m-simplifier.github.io/aya-daw/#prism)と、ピアノの上にドラムが入り、8秒でガラスの音が跳ねます。16秒で最初の一音へ。ゲームでプレイヤーが途中で引き返したら、曲は先へ進めたままピアノだけに戻せます。

Windows 版の `examples/prism-mixes` に、同じ長さの3編成と試聴用の `preview.wav` を収録しました。`examples/prism.loop.json` の24拍目の比率を変えて、展開したフォルダーで次の2行を試してください。1行目で長さと容量を確認し、2行目で新しいフォルダーへ書き出します。

```powershell
.\aya-score.exe loop examples/prism.aya examples/prism.loop.json
.\aya-score.exe loop examples/prism.aya examples/prism.loop.json my-prism
```

[ゲームで混ぜる方法](docs/loop.md) · [MCP からの書き出し](docs/mcp.md) · [譜面](examples/prism.score.json)

## 同じファを、いつ弾くか

[二つの時計、一つの星](https://m-simplifier.github.io/aya-daw/) の左右のピアノは同じ譜面を読みます。8秒で左が走り出し、同じファが左右で約3秒ずれて聞こえます。24秒で二人はまた出会います。配布版の `examples/straight.aya` と `examples/orbit.aya` を聴き比べてみてください。

[時計をHaskellで合成する](docs/time.md) · [分数で拍を書く](docs/exact-beats.md) · [余韻ごと区間を抜き出す](docs/audition.md) · [雨と波を作る](docs/field.md) · [低音を唸らせる](docs/fracture.md) · [音を滑らせる](docs/bend.md)

## 20.8 秒で、鐘が歌い出す

Windows 版の ZIP を書き込み可能なフォルダーに展開し、**Launch.cmd** をダブルクリックしてください。ブラウザーに制作画面が開きます。**AURORA** を選んで Space キーを押します。

ドラムに合わせて八分音符を八つ数えてみてください。鐘が次に鳴るのは、十三個目の八分音符を過ぎたところ。小節の頭と鐘がもう一度そろう 20.8 秒で、合唱がその三音を歌い始めます。声も弦も、弓でこするガラスも、十八のパートすべてを Aya で鳴らしました。

[原曲の WAV](https://github.com/M-simplifier/aya-daw/releases/download/v0.5.0/aurora.wav) · [聴きどころと作り方](docs/music.md) · [音源の仕組み](docs/instruments.md)

## 一度目の歌い出しだけを変える

1. 2本目のトラック「Aurora」で、14小節目から始まるピンクの配置を選びます。
2. **With AI** を開き、手元で試す例から「2半音上げる」を選びます。「例を試す」「差分を表示」の順に押してください。
3. 「A　原曲」と「B　提案」を切り替えると、前後の伴奏も含めて聴き比べられます。「この提案を採用」で反映し、Ctrl+Z で取り消せます。
4. 「保存」で曲を `.aya` に書き出します。「開く」で続きから編集できます。終了時は保存して **Close.cmd** を実行してください。

ここまでの操作は PC の中で完結します。自分で選んだ AI に頼むときは依頼文をコピーし、返ってきた提案を貼り付けます。外部サービスに渡す内容は送る前に確認してください。

[画面の使い方](docs/studio.md) · [ミキサー](docs/mixer-ui.md) · [映像や環境音に合わせる](docs/film.md)

## AI やスクリプトから作る

配布フォルダーで PowerShell を開きます。次の譜例では三度目の一音を直し、元の曲を残したまま別のファイルに保存します。音声機器は不要です。

```powershell
.\aya-score.exe capabilities
.\aya-score.exe build examples\edit-repeat.score.json first.aya
.\aya-score.exe propose first.aya examples\edit-repeat.json | Set-Content -Encoding utf8 proposal.json
.\aya-score.exe apply first.aya proposal.json second.aya
.\aya-score.exe render second.aya second.wav
.\aya-score.exe analyze second.wav
```

| やりたいこと | 手順と譜例 |
| --- | --- |
| 旋律や規則を譜面にする | [譜面 JSON](docs/score-cli.md)・[モチーフ](docs/motif-score.md)・[シンセ](docs/audio-synth.md) |
| 曲の一部を AI に任せる | [範囲編集と試聴](docs/edit.md)・[MCP の接続](docs/mcp.md) |
| カットやゲーム中の出来事に合わせる | [拍と秒の対応](docs/conductor.md)・[イベントから演奏を作る](docs/performance.md) |
| 伴奏を整理し、ゲームに入れるループを作る | [音の経路](docs/mixer.md)・[区間、ステム、余韻](docs/export.md)・[音量と帯域の解析](docs/analysis.md) |
| 曲を止めずにゲーム内の場所に合わせて編成を変える | [同じ位置で切り替えられるWAVと試聴版を作る](docs/loop.md)・[設定例](examples/orbit.loop.json) |
| 外部のエフェクトを使う | [信頼できる CLAP で WAV を処理する](docs/clap.md) |
| 実装を読む | [開発者向けの解説](https://m-simplifier.github.io/aya-daw/developers/)・[設計と資料](docs/architecture.md)・[性能測定](docs/render-engine.md)・[ビルド](README.md#build-on-windows) |

## 対応範囲

Windows x64、WASAPI 共有モード、48 kHz ステレオです。最大64トラック、16バス、256音型、2,048クリップ、展開後131,072音。余韻を含めて同時に256声まで扱います。実際に鳴らせる数は音色やエフェクト、PC によって変わります。

旧版の曲を開けます。以前のアプリで保存すると新しい項目が消えることがあるので、移行時には元の曲を残してください。録音は PC 鍵盤による音符入力に対応します。マイクの多チャンネル録音、ASIO、VST3、外部楽器のリアルタイム演奏には未対応です。試写用の映像と環境音はブラウザーで開き、書き出す WAV には含めません。

Aya のコードとオリジナル譜例のライセンスは [MIT](LICENSE) です。Windows 版には交換できる GNU MP の DLL と対応するソースを同梱します。再配布の前に [依存先のライセンス](THIRD-PARTY.md) をご覧ください。作った曲や読み込んだ素材の権利は保存しても変わりません。
