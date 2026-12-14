# Aya の譜面を MCP クライアントから編集する

曲の一部を AI と一緒に直したいときは、元の `.aya` と作業フォルダー名を選んで `aya-score mcp` を起動します。クライアントはトラックや小節を指定して譜面を調べ、変更前と変更後を同じ区間の WAV で比べられます。採用した案は新しい `.aya` に保存し、Aya の編集画面で開き直せます。

## Codex から曲を開く

配布版の `aya-score.exe` と対象の曲を指定します。 [Codex CLI の MCP 設定](https://learn.chatgpt.com/docs/extend/mcp?surface=cli)

```powershell
codex mcp add aya-take -- 'C:\Aya\aya-score.exe' mcp 'C:\Music\My Song.aya' 'C:\Music\Aya takes'
```

Codex を開き、`/mcp` で `aya-take` のツールが使えることを確認します。たとえば「ベルの3小節目を調べて。最初の1音を四分の一半音だけ上げ、前後を1秒ずつ聴けるようにして」と頼めます。別の曲を扱うときは起動引数の `.aya` を差し替えます。保存済みの案を続けるときは、そのコピーを起動引数に指定します。

作業フォルダーはサーバー起動ごとに作られます。指定名が使用済みなら `Aya takes-2`、`Aya takes-3` のように続きます。作業中の曲はプロセスのメモリにあり、プロセスを閉じるとそのセッションは終わります。

## 1音だけ変えて前後を聴く

次の例は `examples/synth-patches.score.json` を `aya-score build` で `.aya` にした曲「Fold and Bronze」で試せます。

1. `aya_inspect` の `items` から `Bronze bell` を探します。`aya_query` に `{"scope":{"trackId":"bronze-bell","startBar":3,"bars":1},"limit":1}` を渡すと、最初の解決済み音符の `id` が返ります。
2. 同じ `scope` に `noteIds` としてその ID を1つ加え、もう一度 `aya_query` を呼びます。この `scope` と `revision`、`"operations":[{"op":"transpose","semitones":0.25}]` を `aya_propose` の `request` に入れます。
3. `aya_preview` に返ってきた `proposalId` と、たとえば `"range":{"unit":"beats","start":8,"end":10}` を渡します。`takes` に `before/master.wav` と `after/master.wav` の場所が返ります。両方に同じ区間の伴奏が入ります。音声コンテンツを扱える MCP クライアントでは、短い区間に `"inlineAudio":true` を付けると、その場で WAV を受け取れます。
4. 案を採るときは `aya_apply` に `proposalId` を渡します。`aya_save` で作業フォルダーに `project.aya` のコピーを作れます。採らない案は `aya_discard` で候補から外せます。

## 二人の案を一つにして聴く

ベルの音高を変える案と、別の音を短くする案を、同じセッションで `aya_propose` します。`aya_merge` に `{"proposalIds":["proposal-1","proposal-2"]}` を渡すと、両方の変更を入れた新しい `proposalId` が返ります。`aya_preview` で合成前後を比べ、よければ `aya_apply` で採用します。

合成が成功すると、指定した ID が一つの新しい候補に置き換わります。その時点の `sessionRevision` は同じです。二案が同じ音符を変えた場合や同じレーンの編集範囲が重なる場合は、エラーに対象と案の位置が出ます。位置は送った `proposalIds` の先頭を0と数えます。候補はそのまま `aya_preview` や `aya_discard` に渡せます。`aya_apply` で譜面の版が進んだあとは、新しい譜面を起点に残りの案を作り直します。 [譜面編集の合成規則](edit.md#弦とベルの提案を一緒に聴く)

## ツール

| ツール | 引数と結果 |
| --- | --- |
| `aya_inspect` | 曲の大きさと現在の版を返します。`section` で `tracks`、`patterns`、`markers`、`buses` を選べます。 |
| `aya_schema` | `kind` が `edit`、`export`、`loop`、`performance` のいずれか。要求の構造と例を返します。 |
| `aya_query` | `scope` を調べます。`collection` は `notes`、`clips`、`crossing`、`omitted`、`automation`、`markers`。`proposalId` を指定すると候補の譜面を調べます。 |
| `aya_propose` | `request` に選択範囲と操作を渡します。プレビュー用の `proposalId` と差分の最初の16件が返ります。 |
| `aya_merge` | `proposalIds` に同じ版の候補を2〜6件指定します。合成できれば、その候補を新しい `proposalId` に置き換え、差分の最初の16件を返します。 |
| `aya_preview` | `range` に `unit`、`start`、`end` を渡します。`proposalId` を省くと現在の譜面の WAV が1本、指定すると前後の WAV が2本できます。 |
| `aya_apply` / `aya_discard` | `proposalId` を使って案を適用するか、候補から外します。 |
| `aya_save` | 現在の版を新しい `project.aya` に保存します。 |
| `aya_export` | 現在の版のミックスやステムを書き出します。`request` は [書き出しの設定](export.md) と共通です。省くとマスターの PCM24 WAV になります。 |
| `aya_loop` | 現在の版から同じ長さの編成を揃えます。`request` に [loop の設定](loop.md) を指定します。`planOnly` が `true` なら時間と容量だけを調べます。 |
| `aya_perform` | `rules` と `events` を現在の曲に当てはめ、演奏結果を WAV にします。`request` で範囲やステムを指定できます。 |

絶対時刻は先頭がゼロです。`beats` は四分音符単位、`seconds` は秒、`frames` は 48,000 Hz のフレームで、終点は範囲に含みません。小節番号 `startBar` は1から数えます。`aya_query` と `aya_inspect` は `limit` 件を返し、続きを見るときは `nextOffset` を次の `offset` に渡します。ステムやキューの全一覧は、書き出し先の `manifest.json` で確認できます。

`examples/prism.aya` を開いて、`aya_loop` に次の引数を渡してみてください。

```json
{
  "planOnly": true,
  "request": {
    "rmsDbfs": -18,
    "states": [{"id": "soft", "mute": ["glass","halo"]}],
    "path": {"unit":"beats","points":[[0,"soft"],[16,"master"]]}
  }
}
```

`plan.lengthFrames` が一周、`plan.wavBytes` が試聴を含むWAVの合計容量です。`fitsExportLimit` は1回の上限に収まるかを示します。セッションの残量やディスクの空き容量は含みません。計画だけなら出力枠を使いません。

同じ `sessionRevision` で `planOnly` を `false` にするか省略すると、書き出し先の `directory` と `manifestFile` が返ります。要約では拍、マーカー、試聴の地点を先頭16件ずつ、各編成の `mute` を8件まで示します。全件数は `beatCount`、`markerCount`、`preview.pointCount`、各ファイルの `muteCount` にあります。全件は `manifest.json` に残ります。

`aya_perform` では、たとえば同じ曲の `bell-riff` をイベントで呼び出し、停止の合図から無音にする WAV を作れます。演奏後も `aya_save` は編集で採用した譜面を保存します。

```json
{
  "rules": {
    "version": 1,
    "rules": [{ "id": "echo", "on": "hit", "track": "bronze-bell", "pattern": "bell-riff" }],
    "silenceOn": "stop"
  },
  "events": {
    "version": 1,
    "events": [{ "name": "hit", "frame": 4800 }, { "name": "stop", "second": 0.4 }]
  },
  "request": { "mode": "range", "range": { "unit": "seconds", "start": 0, "end": 1 } }
}
```

## 使える範囲と上限

クライアントに渡すのは、起動時に選んだ曲の閲覧と作業コピーの編集、サーバーが作った専用フォルダーへの保存・書き出しです。元の曲は読み取り専用で開きます。ツールの引数は音符、区間、演奏規則などの音楽情報に限られます。`.aya` 内の素材は Aya に埋め込まれた音声を使います。

候補は同時に6件、譜面の一覧は1ページ32件まで。MCP メッセージは1行512 KiB、読み込む `.aya` は192 MiBまでです。通常の試聴は WAV 1本あたり5 MiB、インライン音声は768 KiBです。後者はステレオ PCM16 でおよそ4秒に相当します。書き出しは1回256 MiBまでです。1セッションで128回までファイルを作成でき、譜面と WAV の合計の上限は1 GiBです。操作には45秒の上限があります。長いレンダーでは短い範囲や少数のステムを指定してください。範囲の途中から聴く場合も、残響などをそろえるために先頭から音を計算します。

譜面や引数のエラーは `isError` と `structuredContent.errors` で返ります。たとえば `stale-proposal` が返ったら、最新の版から候補を作り直します。プロトコルやツール名のエラーは JSON-RPC の `error` で返ります。アプリケーションの標準出力は UTF-8 の MCP メッセージ専用です。

## 開発時の接続試験

Node.js で、同梱の小さな MCP クライアントから実行ファイルを直接試せます。接続、ページ送り、提案の合成と競合、試聴と採用後の WAV の一致、元ファイルとの比較、保存した曲の再読込、ステム、終了イベント後の無音を検査します。試験の WAV とプロジェクトは `.work/mcp-smoke/` に残ります。

```powershell
node tests/mcp/smoke.mjs 'C:\Aya\aya-score.exe'
```

`2026-07-28` の `server/discover` と毎回の `_meta` に加え、`2025-11-25` と `2025-06-18` の `initialize` を実装しています。同じ編集・出力処理をどの版からも呼べます。 [現行の stdio 仕様](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio)、[初期化を使う接続の仕様](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle)、[ツールと音声コンテンツの仕様](https://modelcontextprotocol.io/specification/2026-07-28/server/tools)
