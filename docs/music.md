# AURORA / 十三番目の鐘

最初の三音を口ずさんでみてください。ファ♯から五度跳んでド♯、その半音上のレ。曲の最後にもう一度、このレを歌う機会があります。

Windows版では、Ayaで `examples/aurora.aya` を開くと、18本のトラックをひとつずつ聴けます。合唱も擦弦も、弓でこするガラスも、Ayaの音源で演奏します。録音素材は使っていません。

## 鐘がドラムに追いつくまで

**0:00**　ドラムに合わせて四つ数えてください。鐘が二度目に入るのは、次の小節の三拍目の裏です。一小節に八分音符は8個。鐘の音型 `strike` を八分音符13個おきに置くと、小節の先頭を0として、最初の音が **0、5、2、7、4、1、6、3** の順にずれていきます。

**0:20.8**　8回鳴って13小節が過ぎました。次の一拍目で合唱の「Aurora」が、鐘と同じ高さ、同じリズムで歌い出します。レを長く伸ばし、ド♯、シ、ラと下りたところからが、鐘の知らない歌です。

**1:24.8**　同じ歌が戻ります。最初のサビでソだった低音はシに変わり、ドラムが二小節休みます。前はソの長七度だったファ♯が、今度はシの完全五度です。二つのサビは同じ音型 `cantus-aurora` を使っています。

**1:37.6**　ベースがレ、ド♯、ファ♯と逆から弾きます。後ろのドラムは四拍子のまま、ベースはまた八分音符13個おき。次に頭が揃う1:58.4で、今度は弦と鍵盤が三拍ずつワルツを刻みます。ここでテンポを150から120に落とし、144、150と駆け上がります。

**2:34.6**　九度目の鐘。ここから四度、三音とも鳴ります。十三度目の鐘が鳴る2:45では、二音目で鐘が途切れます。2:45.6、合唱がレだけを引き取ります。冒頭ではロ短調の短三度だったレが、ここでニ長調の主音になります。

## 歌が埋もれたら

最初のサビで「Aurora」と「Twelve below」を聴き比べてみてください。高い声だけだと、管楽器のようにも聞こえました。そこで、声が一瞬弱まるところで口をすぼめ、レを伸ばしながら「オ」から「ア」へ開きました。下の声は一オクターブ低く、ほんの少し遅れて同じ母音を歌います。二人の口の動きは `vowel`、息の強さは `expression` で変えられます。

歌が始まると、ミキサーで `strings` の850 Hz付近と `keys-bus` の1,060 Hz付近を抑えています。どちらも `dynamicEq` の `key` は主旋律の `cantus` です。歌が休めば弦や鍵盤が前に出ます。

## 最後のレを鐘にも鳴らす

Windows版のフォルダーで PowerShell を開き、[譜面](../examples/aurora.score.json)から二つの演奏を作ります。書き出し先は空いている名前を選んでください。

```powershell
.\aya-score.exe build .\examples\aurora.score.json original.aya
.\aya-score.exe render original.aya original.wav
.\aya-score.exe perform original.aya .\examples\aurora.rules.json .\examples\aurora.events.json echo.aya
.\aya-score.exe render echo.aya echo.wav
```

[演奏の規則](../examples/aurora.rules.json)は、[三つの合図](../examples/aurora.events.json)で最初の三音を選びます。`echo.wav` では1.3秒から一オクターブ下の爪弾きが左から右に渡ります。ワルツの頭では鐘がその順番を逆にたどります。最後のレは合唱と鐘が一緒に鳴らします。最後だけ元に戻すには、合図のファイルから `answer` の行と直前の行末のカンマを消し、`original.aya` にもう一度 [perform](performance.md) を使ってください。

## Haskellの原稿から譜面を作る

楽器の出入りや和音を変えるなら、[作曲用の原稿](https://github.com/M-simplifier/aya-daw/blob/main/scripts/compose-aurora.hs)を使えます。ソース版のルートで、Ayaのビルドに使ったGHCとCabalを選び、次を実行します。配布版の譜面を再生、編集するだけならこの手順は不要です。

```powershell
$store = (cabal path --output-format=json | ConvertFrom-Json).compiler.'store-path'
runghc "-package-db=$store/package.db" -package=aeson scripts/compose-aurora.hs my-aurora.score.json
```

`ring` と `firstLight` は鐘、`call` は合唱の歌い出しです。歌い出しの三音目だけを74から76に変えると、レを期待するところで歌がミまで上がります。鐘と最後のレはそのまま残ります。

## 作曲の手がかり

先に聴いた伴奏が、あとで同じ旋律だけを聴いたときの和音や拍の感じ方に影響したという[聴取実験](https://pubmed.ncbi.nlm.nih.gov/21553992/)を読み、最後は音色が変わってもレを待てるだろうかと考えました。[リズムの複雑さと体を動かしたくなる感覚を拍子別に調べた実験](https://pubmed.ncbi.nlm.nih.gov/41402552/)からは、鐘を自由にずらす一方で、足で追える四拍子を残す着想を得ました。どちらの実験も、この曲を聴いた人の反応を調べたものではありません。
