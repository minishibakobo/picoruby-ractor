# ビルド

> **対象**: このgemを使う人（自分のアプリでRactorを使う人）

最初の動かし方は[README](../README.md#動かす)にあります。ここは、設定を変えるときと、wasmの手順です。

以下、PicoRubyの作業ツリーの中で、このリポジトリを隣に置いた形で書きます。設定の名前、既定の値、gemの扱いは、このコミットのものです。確かめたPicoRubyは`bfe79ff14051f0820415361abd3821a69392cfed`です。

## 設定

多くの場合、変える必要はありません。設定は、Ractorの置き場所になるVM（Rubyを動かす本体）の数や、メモリの分け方を決めるものです。build configには次のように書きます。

```ruby
conf.gem(gemdir: "/path/to/picoruby-ractor/gems/picoruby-ractor") { |g| g.ractor vms: 4 }
```

| 名前 | 環境変数 | 意味 | 書かないとき |
|---|---|---|---|
| `vms:` | `RACTOR_VMS` | Ractorが乗るVMの数。上限はmruby-taskが扱えるVMの数で決まり、`bfe79ff`の既定では7。同時に計算が進む数になる。`0`ならRactorごとに1つ、`:cores`なら使えるコアの数 | PCとLinuxは`:cores`、1スレッドのwasmは1、スレッドありのwasmとマイコンは0 |
| `heap:` | `RACTOR_HEAP_BYTES` | VMごとの専用ヒープのバイト数。PicoRubyの`alloc_estalloc: true`と、GNU ldかlldが要る | 全体で1つのヒープ |
| `share:` | `RACTOR_SHARE=1` | `:frozen`で、凍結した中身を共有する。64ビットだけで、先に[mrubyへ差分を当てる](design.md#凍結した中身の共有) | `:copy`。写して渡す |
| `moved:` | `RACTOR_MOVED` | `:checked`か`:fast`。`move: true`で渡した後の使用を、[どこまで確かめるか](#moveした後の使用を確かめる) | `:checked`。どこに残した参照からでも例外にする |
| `gems:` | | Ractorの中でも使うCのgemの名前 | |

- build configと環境変数の両方に書くと、build configが勝ちます。`vms: 0`と`vms: 4`の違いは[設定で変わる作り](design.md)にあります。
- 付属の`build_config/host.rb`は環境変数で設定します。32ビットにする`RACTOR_BITS=32`などの一覧は、ファイルの先頭にあります。
- 設定を変えるときは、`RACTOR_TARGET=名前`で出力先を分けます。同じ出力先のままだと、前の設定の物が混ざることがあります。

## moveした後の使用を確かめる

`move: true`で渡した物は、送った側では使えなくなります。`moved: :checked`（既定）では、配列、Hash、インスタンス変数、ブロックに残した参照から使っても例外になります（[CRubyと同じく例外にならない書き方](cruby.md#書き方は同じで動きが違う)もあります）。

```ruby
lines = ["a log line".dup]
port.send(lines[0], move: true)
lines.join("\n")   # TypeError。moved: :fast では、空の行になる
```

このために、物の型を見るたびにメモリを1回多く読みます。Ractorを使わないコードにもかかります。PicoRuby `bfe79ff`、64ビットのLinuxでは、多くの題材で差は数%まで、メモリは同じでした。AOT（`conf.aot`）を使うと7〜12%遅くなりました（[数字](benchmarks.md#moveした後の使用を確かめる費用)）。

AOTで速さを優先するなら切れます。ローカル変数に残した参照は、切っても例外になります。

```ruby
conf.gem(gemdir: "/path/to/picoruby-ractor/gems/picoruby-ractor") { |g| g.ractor moved: :fast }
```

- どちらでビルドしたかは、`Ractor.supports?(:checked_moves)`で分かります。
- mrubyのソースは書き換えません。ビルドの出力先に、ヘッダ2つの写しを作って使います。このgemが知らない版のmrubyでは、ビルドがエラーで止まります。
- 32ビットとwasmの付属の設定は`MRB_WORD_BOXING`なので、費用なしで確かめられます。`:fast`にしても変わりません。

### メモリを減らしたいとき

64ビットでも、`MRB_WORD_BOXING`を選ぶと、値1つが16バイトから8バイトになります。移動した物の使用も、費用なしで例外になります。gemを足す前に書きます。

```ruby
conf.cc.defines << "MRB_INT64" << "MRB_WORD_BOXING"
```

同じ条件で、整数の配列は30%、Hashは19%、メモリが減りました。代わりに、63ビットに収まらない整数の計算は約1.9倍、AOTを使った題材は20〜32%、時間が増えました。凍結した中身の共有（`share: :frozen`）とは一緒に使えません。

## ほかのgemを足す

`picoruby-ractor`と同じように、使うgemを1行ずつ足します。PCのビルド（`build_config/host.rb`）には、次の4行が最初から入っています。

```ruby
here = "/path/to/picoruby-ractor"
conf.gem gemdir: "#{here}/gems/picoruby-ractor"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-sharing"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-active-object"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-pipeline"
```

| gem | プログラムに書く`require` |
|---|---|
| `picoruby-ractor-sharing` | `ractor-sharing` |
| `picoruby-ractor-active-object` | `ractor-active-object` |
| `picoruby-ractor-pipeline` | `ractor-pipeline` |
| `picoruby-ractor-socket` | `ractor-socket` |
| `picoruby-ractor-picobrick` | `picobrick-ractor` |

使い方の見本は[examples/03_sharing.rb](../examples/03_sharing.rb)です。

## ソケットとWebサーバ

Ractorの中でソケットを使うには、専用のgemが要ります。LinuxのPCで、64ビットのときに使えます。macOSでは試していません。

`picoruby-socket`がOpenSSLを使うので、その開発用ファイルを先に入れます。Ubuntuなら`libssl-dev`、macOSならHomebrewの`openssl`です。macOSでは、Homebrewに入れた場所を自分で探します。ほかの場所にあるときは、`include/`と`lib/`のあるディレクトリを`OPENSSL_DIR`に渡します。

```sh
RACTOR_WEB=1 RACTOR_TARGET=web MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
build/web/bin/picoruby server.rb
```

自分のbuild configに入れるときは、ソケットのgemに設定を渡します。OpenSSLとのリンクも、この設定に入っています。

```ruby
here = "/path/to/picoruby-ractor"
require "#{here}/gems/picoruby-ractor-socket/build"
conf.gem core: 'picoruby-socket', &RACTOR_SOCKET
conf.gem gemdir: "#{here}/gems/picoruby-ractor"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-socket"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-picobrick"   # Webサーバも使うとき
```

## CのgemをRactorの中で使う

Cで書かれたgemは、使ってよいと登録したものだけがRactorの中で使えます。登録してよいのは、Cの`static`変数や大域変数に、VMの状態（クラス、オブジェクト、`mrb_state`など）を置いていないgemです。中身が決まった定数の表だけなら問題ありません。

`bfe79ff`で確かめたgemは最初から登録してあります。一覧は`gems/picoruby-ractor/mrbgem.rake`の`safe_gems`です。ほかのgemは、ソースを確かめたうえで次のどちらかを書きます。

- そのgemの`mrbgem.rake`に`def spec.ractor_safe? = true`
- build configに`g.ractor gems: ["gemの名前"]`。例えばPicoRuby `bfe79ff`の`Dir`は、`gems: ["mruby-dir"]`と書くと4つのRactorから同時に使えました

Rubyだけで書かれたgemは、何もしなくて使えます。

## wasm

[Emscripten](https://emscripten.org/)が要ります（確かめた版は7.0.0）。

```sh
source /path/to/emsdk/emsdk_env.sh
MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/wasm.rb" rake
node ../picoruby-ractor/test/wasm.mjs build/picoruby-wasm-test/bin/picoruby.js ../picoruby-ractor/examples/01_first.rb
```

| | 1スレッド（既定） | スレッドあり（`RACTOR_WASM_THREADS=16`） |
|---|---|---|
| 計算が同時に進むか | 進まない。順番に少しずつ動く | 進む。fib(30)を4回で755 → 252ミリ秒 |
| ページに要るHTTPヘッダー | なし | `Cross-Origin-Opener-Policy`と`Cross-Origin-Embedder-Policy` |
| メインがRactorを待つ間 | ページは動き続ける | **ページが止まる** |
| Ractorの数 | 1,000個で全体32 MB | 用意したスレッドの数まで。17個目で止まる |

- 1スレッドでも、ページを止めずに多くの仕事を並べられます。まずこちらを使います。
- Ractorの中からJavaScriptは呼べません。メインで呼び、結果をRactorへ送ります。
- 外からのシグナルがPicoRubyに届かない環境では、`trap(:INT)`のブロックは動きません。PicoRuby `bfe79ff`のwasmがこれに当たり、NodeでCtrl+Cを押すとNodeごと止まります。
- 付属の実行役を使わず、自分のJavaScriptからPicoRubyを少しずつ動かすとき（Cloudflare Workersなど）は、終わった`Task`の`close`を呼びます。閉じないと残り続け、だんだん遅くなります。Workersの開発用サーバでは動きましたが、本番では試していません。
- 出力先の名前は`build/picoruby-wasm-test`で決まっています。2通り作るときは、PicoRubyのツリーを分けます。

## ESP32-S3（QEMU）

R2P2-ESP32に足して、QEMUの中で動かせます。手順は[esp32/README.md](../esp32/README.md)にあります。実機では試していません。
