# 開発の手順

> **対象**: このgem自体を直す人

テスト、計測、移植の手順です。コードの地図と、崩してはいけない約束は[index.html](index.html)にあります（ブラウザで開きます）。このコミットのものです。

## 用意

[README](../README.md#動かす)のとおり、PicoRubyを隣（`../picoruby`）に置きます。別の場所なら、環境変数`PICORUBY`で指します。CRubyと比べるときは、CRuby 4.1の`ruby`を`CRUBY`で指します。

`rake`で、できることの一覧が出ます。目的で3つに分けています。

| 名前 | 目的 |
|---|---|
| `quality:*` | 正しく動くか |
| `speed:*` | 速さとメモリ。ほかの仕事を止めて測る |
| `load:*` | 長く動かして、止まったり増え続けたりしないか |

ビルドの出力先（`RACTOR_TARGET`）は、設定ごとに分けます。`Rakefile`の`BUILDS`が、設定と名前の対応です。

## 直したら回すもの

ふだんは`rake quality:test`だけで足ります。変わった所だけをビルドし直します。

| 直した所 | 足すもの |
|---|---|
| `src/guest.c`、ソケット、Webサーバ | `quality:settings`、`quality:tsan` |
| `mrbgem.rake`の`safe_gems` | `quality:lint` |
| Cのコード全般 | `quality:asan` |
| `src/region.c`、`patches/mruby-shared-contents.patch` | `quality:share`（[パッチを当てた](design.md)PicoRubyを`PICORUBY`に渡す） |
| `src/message.c`、`src/code.c`。Cの中で新しく作った物を持ったまま、ほかの物を作る所 | `quality:asan`、`quality:gc_stress` |
| wasmに関わる所 | `quality:wasm` |
| 環境で結果が変わる振る舞い | `quality:lint` |
| CRubyとの違い | `quality:compat` |
| `examples/picobrick-ractor` | `quality:settings`（その中の`web`） |
| 公開するメソッド、`sig/`、文書のコード例 | `quality:types`（rbs、rdoc、steepのgemが要る） |

テストの最後には、成功した数と、飛ばした数と理由が出ます。

```
101 tests: 98 passed, 3 skipped, 0 failed
```

その環境で動かせないテストは、`skip "理由"`と書いて飛ばします。何も確かめずに終わったテストは、失敗になります。ソケットとWebサーバのテストは、それが入ったビルド（`web`と`tsan`）だけで動きます。入っていないビルドでは、そのことが1行出ます。

`quality:tsan`では、`src/guest.c`の`host_signal`への指摘だけが残ります。計算中のVMに譲るよう頼む印で、mruby-taskのタイマーと同じ書き方です。

GCから守り忘れた物を見つけるのは`quality:gc_stress`です。割り当てのたびに全部のGCを走らせます。ヒープを小さくした`quality:settings`の`bits32`でも、GCがたまたま走る場所にある守り忘れなら短い時間で見つかりますが、メモリを伸ばす瞬間だけに壊れるものは見逃します。`bits32`が見るのは、メモリが足りなくなったときの動きです。

`quality:compat`は、207本の小さなプログラムをCRubyとこのgemで動かし、違う結果を1本ずつ出します。自分のアプリを調べる道具ではありません。それは[lint](lint.md)です。

CRuby付属のRactorのテストは、CRubyのソースの`bootstraptest/test_ractor.rb`を渡して動かします。

```sh
ruby compat/bootstraptest.rb /path/to/test_ractor.rb /path/to/ruby ../picoruby/build/ractor/bin/picoruby result.json
```

## 数字を測り直す

[計測](benchmarks.md)の節と、測るタスクです。CRubyと比べるものは`CRUBY`を指します。

| 節 | タスク |
|---|---|
| CRubyと比べる | `speed:compare` |
| Ractorなしの書き方と比べる | `speed:worth` |
| Fiber、Task、Ractorを比べる | `speed:which`。1件の重さの表は`bench/worth/when.rb` |
| サーバ | `speed:http`（wrkが要る）、`speed:websocket`。[picobrick-ractor](../examples/picobrick-ractor)の表は`speed:picobrick`（wrkが要る） |
| 大きな表を渡す | `speed:share` |
| 長く動かす | `load:ractors`、`load:server`（wrkが要る） |
| [ビルド](build.md#wasm)のwasmの表 | `speed:wasm` |

## できることの一覧とlint

ビルドすると、その設定でRactorにできることの一覧`build/名前/ractor_capabilities.json`が出来ます。lint、`Ractor.supports?`、テストが同じ一覧を使います。一覧だけなら、コンパイラなしで作れます。

```sh
cd ../picoruby
MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/targets/esp32.rb" rake ractor:capabilities
```

| 項目 | 中身 | 決め方 |
|---|---|---|
| `behaviours` | 結果が環境で変わる書き方と、起きること | `capabilities/behaviours.rb`の表。1件ごとに、確かめるプログラムが付いている |
| `raises`、`kernel_raises` | Ractorの中で必ず例外になるメソッド | gemのソースを読む（`capabilities/scan.rb`） |
| `constants` | そのビルドにあるクラス | 同上 |
| `features` | `Ractor.supports?`の答え | gemの名前 |

振る舞いを変えたら`behaviours.rb`も直し、`sh lint/capabilities/update.sh ../picoruby /path/to/ruby-4.1`で付属の一覧を作り直します。lintに知らせを足すときは、`lint/test/cases.rb`に、知らせるべきコードと、知らせてはいけない正しいコードの両方を足します。`quality:lint`が、lintの答えを実際の動きと突き合わせます。

## 説明と型の置き場所

同じことを何か所にも書かないように、置き場所を決めてあります。食い違いは、右の列のものが見つけます。

| 書くこと | 置き場所 | 食い違いを見つけるもの |
|---|---|---|
| メソッドの使い方、引数、戻り値、例外、例 | Rubyのソースの、RDocの書き方のコメント（英語）。Cで書いたメソッドの分は`gems/picoruby-ractor/mrblib/ractor.rb`の`##`の塊 | `test/documents.rb`が例を動かす。`test/types.rb`が書き忘れを見つける |
| 型 | `sig/`。`Ractor`自体は、CRubyの型がrbsにあるので、足した物だけ | `test/signatures.rb`が、出来たバイナリのメソッドと引数に突き合わせる |
| `sig/`の中の説明 | 手で書かない。`ruby test/types.rb write`がソースから写す | `test/types.rb` |
| 環境ごとの違い | `capabilities/behaviours.rb` | `quality:lint` |
| CRubyとの違いの説明 | [CRubyとの違い](cruby.md) | `quality:compat` |

`active-object`と`pipeline`のソースは上流の写しなので、説明を足しません。`sig/`だけを直します。

## ほかの環境へ移す

環境ごとに要るのは、鍵、待ち合わせ、スレッド、時計、メモリ、タイマーの関数です。宣言は`gems/picoruby-ractor/include/ractor_hal.h`、実装の例は`ports/posix/hal.c`と`ports/esp32/hal.c`にあります。相乗りするVMの数（`vms:`）の上限は、mruby-taskが扱えるVMの数（`MRB_TASK_MAX_VMS`）から、メインの1つを引いたものです。`bfe79ff`の既定では7です。RP2350などのほかのマイコンは試していません。

## PicoRubyの版を上げるとき

動きが変わった所は、テストが見つけます。`mrb_type`の行が変わっていると、ビルドがエラーで止まるので、`object_types.rb`を合わせます。`quality:test`、`quality:settings`、`quality:lint`、`quality:compat`、`quality:wasm`を回し、文書の`bfe79ff`と、それを使って書いた例と数字を直します。`safe_gems`のgemは、Cのソースに`static`な状態が増えていないかを見ます。

picobrickの版を上げるときは、`examples/picobrick-ractor/mrbgem.rake`のコミットとファイルのSHA-256、`build_config/`のコミットを合わせます。合わないと、ビルドが止まります。

## 分かっている弱点

- 空いているVMがあっても、Ractorは最初に入ったVMから動きません。重さが偏ると、計算が並ばないことがあります。
- 1件の計算が重く混み合うと、続けて送ってくる相手が先に進み、ほかが長く待ちます。
- Ractorの中の`IO.select`は、2つ以上を待つとき2ミリ秒ごとに見直します。1つのRactorで多くの接続を待つ形は遅くなります。
- メインのVMは、暇なときソケットを約4ミリ秒ごとに見ます（PicoRuby `bfe79ff`のpicoruby-socket）。
- 待っている接続が4,000本あると、1,000本のときより毎秒の件数が2〜3割減りました（VM 3つに相乗り）。
