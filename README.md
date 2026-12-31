# picoruby-ractor

> **対象**: PicoRubyのプログラムで`Ractor`を使いたい人。このgemを直す人は[開発](#開発)へ

PicoRubyで、CRuby 4.1と同じ書き方の`Ractor`を使えるようにするライブラリ（mrbgem）です。重い計算を複数のコアに分けたり、多くの接続を同時にさばいたりできます。mruby版のPicoRuby用で、mruby/c版（FemtoRuby）は[未対応](#動く環境)です。

```ruby
require 'ractor'

def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)

ractors = [20, 21, 22, 23].map { |n| Ractor.new(n) { |x| fib(x) } }
p ractors.map(&:value)   # => [6765, 10946, 17711, 28657]
```

`Ractor.new`に渡したブロックは、すぐに動き始めます。4コアの機械なら、4つの計算が同時に進みます。`value`は、終わるのを待って結果を受け取ります。

動いているRactorに、後から仕事を送ることもできます。

```ruby
counter = Ractor.new do
  words = 0
  while (line = Ractor.receive)   # 届くまで待つ。nilが届いたら終わる
    words += line.split.size
  end
  words
end

["hello world", "good morning ruby"].each { |line| counter << line }
counter << nil
p counter.value   # => 5
```

書くときの決まりは3つです。

- メソッドとクラスは、上の`fib`のように、ブロックの中でそのまま使えます。
- 外側の変数にある文字列や配列は、直には使えません（`Ractor::IsolationError`になります）。引数か`<<`で渡すと、写しが届きます。
- ブロックの中で起きた例外は、`value`を呼んだ所で`Ractor::RemoteError`になります。

**試作です。** 版の付いたリリースはなく、クラスの作りも使い方も変わることがあります。ここと`docs/`の内容は、PicoRuby `bfe79ff`との組み合わせのものです。このコミットのgemで動かし直したのは、Linux（x86_64と32ビット）とwasm（既定の1スレッド）です。ESP32-S3の結果、CRubyとの比較、計測の数字は、少し前のgemで確かめたものです。

## 向いていること

- **ログの集計や画像の変換のような、重い計算を分ける。** 4コアなら、分けない同じPicoRubyのプログラムと比べて、およそ2〜4倍速くなります。まずコアの数に分け、1つが数十ミリ秒以上かかる仕事から試すのが目安です。PicoRubyに元からある`Task`と`Thread`では、計算を分けても速くなりません。
- **WebサーバやWebSocketで、多くの接続を同時にさばく。** 待っているRactorが1,000個で、プロセス全体が約8 MBです。CRuby 4.1.0のRactorでは約54 MBです。
- **裏で計算しながら、表の応答を止めない。**

次の場合は、ほかの物が向きます。

- **待つ相手が数十くらいで、計算が軽い**: 元からある`Task`で間に合います。境目は[使い分け](docs/guide.md)にあります。
- **計算そのものの速さがいちばん大事**: どちらも分けずに1本で動かすと、CRubyの方が、単純な計算で約2倍、JSONの読み取りが中心の処理で約10倍速いです。

## 動く環境

| 環境 | 確かめたこと |
|---|---|
| Linux（x86_64） | テストが全部通る |
| ブラウザとNode.js（wasm） | wasmで動かせるテストは全部通る。既定では1スレッドなので、計算は速くならない |
| ESP32-S3（QEMU） | 見本が動く。[通らないテスト](esp32/README.md#気をつけること)が1〜2件ある。実機では試していない |
| macOS（Apple Silicon） | 27.3.1で、テストが全部通る。ソケットのgemは試していない |
| Windows | 試していない |
| Raspberry Pi Pico（RP2040、RP2350） | 動かない。この基板に合わせた部分（port）がまだない |

**mruby/c版のPicoRuby（FemtoRuby）は未対応です。** このgemは、VMごとにメモリもクラスも別々に持つ作りに頼っています。VMどうしがそれらを共有し、同時に触る備えもない場合は、安全に並べて動かせません。PicoRuby `bfe79ff`に入っているmruby/cがこれに当たります。対応は今後の課題です。

## 動かす

LinuxとmacOSでの手順です。wasmは[ビルド](docs/build.md#wasm)、ESP32-S3は[専用の手順](esp32/README.md)にあります。

ビルドに、Git、CRuby（3.3で確かめました）、Cコンパイラ（LinuxではGCC、macOSではXcodeのコマンドラインツール）を使います。Ubuntuなら次で揃います（24.04で確かめました）。

```sh
sudo apt-get install git ruby rake gcc make
```

このリポジトリとPicoRubyを隣に並べて、ビルドします。取ってくる物は合わせて約1 GB、ビルドは4コアの機械で1分ほどです。

```sh
git clone https://github.com/minishibakobo/picoruby-ractor
git clone https://github.com/picoruby/picoruby
cd picoruby
git checkout bfe79ff14051f0820415361abd3821a69392cfed   # 動作を確かめた版
git submodule update --init --recursive --depth 1
MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
build/ractor/bin/picoruby ../picoruby-ractor/examples/01_first.rb
```

最初に`6765`と`[2, 4, 6]`が出れば動いています。続く英語の文は、見本がわざと起こした例外です。自分のプログラムは、最後の行のファイル名を替えて動かします。ほかの見本は[examples/](examples)にあります。応用の見本は、Webサーバの[picobrick](https://github.com/minishibakobo/picobrick)を、アプリを書き換えずに速くする[picobrick-ractor](examples/picobrick-ractor)です。

## 自分のビルドに入れる

PicoRubyは、組み込むgemをbuild configというRubyのファイルに書いてビルドします。上の手順では`build_config/host.rb`がそれです。自分のbuild configがあるなら、`conf.gem`や`conf.gembox`が並んでいる所に次の1行を足して、ビルドし直します。`bfe79ff`以外の版のPicoRubyでは試していません。

```ruby
conf.gem gemdir: "/path/to/picoruby-ractor/gems/picoruby-ractor"
```

プログラムの先頭には`require 'ractor'`と書きます。同時に動かす数やメモリの設定は[ビルド](docs/build.md)にありますが、多くの場合は変える必要がありません。

## 主な制限

CRubyのRactorと同じ制限があります。例えば、グローバル変数と、`LIST = ["a"]`のように書き換えられる物が入った定数は、Ractorの中で読めません。定数は`LIST = Ractor.make_shareable(["a"])`と書けば読めます。

書き始めると、次の点によく当たります。

- Ractorの中では`Task`と`Thread`を作れません（`Ractor::Error`になります）。代わりに`Ractor.new`を使います。
- `Array.new(n) { }`、`Hash.new { }`、`sort { }`のブロックの中では、`receive`や`value`で待たないでください。ほかのRactorも止まることがあります。`each`や`map`の中なら待てます。
- `make_shareable`で凍結した物も、既定では渡すたびに写します。大きな表を何度も渡すと遅くなります。
- 何百個も作るときは、Ractorの中から作ります。プログラムの一番外側（メイン）で`Ractor.new`すると、1回に数ミリ秒かかることがあります。数個なら気にしなくて大丈夫です。
- Ractorの中でソケットを使うには、[gemを足したビルド](docs/build.md#ソケットとwebサーバ)が要ります。

次の条件に当たるものは、Ractorの中で使えません。メインでは、ふだんどおり使えます。名前は`bfe79ff`での例で、全部ではありません。

| 条件 | 例 |
|---|---|
| gemのCのコードが、Rubyの実行環境（VM）はプログラムに1つだけという前提で書かれている | `Regexp`と正規表現リテラル、`Task::Queue`、`Mutex` |
| Cで書かれたgemで、Ractorで使ってよいとまだ登録されていない | `Dir`、`eval`。確かめたgemは[build configで足せる](docs/build.md#cのgemをractorの中で使う) |

使えるかどうかは、`Ractor.new { Ractor.supports?(:regexp) }.value`のように、gemの名前から`picoruby-`や`mruby-`を除いたもので調べられます（`Regexp`は`picoruby-regexp`の中にあります）。違いの一覧は[CRubyとの違い](docs/cruby.md)にあります。

## 入っているgem

必要なのは1つ目だけです。「動かす」の手順のビルドには、4つ目までが入っています。自分のビルドには、使うものだけを[足します](docs/build.md#ほかのgemを足す)。

| gem | 内容 |
|---|---|
| `picoruby-ractor` | `Ractor`本体 |
| `picoruby-ractor-sharing` | Ractorの間で値を安全に共有する`TVar`、`LockVar`、`LockHash`、`KeyLockHash` |
| `picoruby-ractor-active-object` | 専用のRactorの中で動くオブジェクトを作る`ActiveObject`、`ActorHash`、`Future` |
| `picoruby-ractor-pipeline` | 工程をつないで並列に流す`Pipeline` |
| `picoruby-ractor-socket` | Ractorの中で使えるソケット |

`active-object`と`pipeline`は、Koichi Sasadaさんの[ractor-sharing](https://github.com/ko1/ractor-sharing)と[ractor-pipeline](https://github.com/ko1/ractor-pipeline)を移植したものです。`sharing`は、書き方をractor-sharingに合わせて新しく書きました。

## もっと知りたいとき

| 知りたいこと | 文書 |
|---|---|
| Fiber、Task、Ractorのどれを使うか。サーバを作るときの注意 | [使い分け](docs/guide.md) |
| CRubyのコードがそのまま動くか | [CRubyとの違い](docs/cruby.md) |
| 自分のコードに、使えない書き方やCRubyとの違いがないか調べる | [lint](docs/lint.md) |
| メソッドの説明を読む。型で間違いに気づく | [型と説明](docs/types.md) |
| ビルドの設定、ほかのgemの足し方、wasm | [ビルド](docs/build.md) |
| VMの数やメモリの設定を選ぶ | [設定で変わる作り](docs/design.md) |
| 速さとメモリの数字 | [計測](docs/benchmarks.md) |

## 開発

このgemを直す人の入口は[docs/index.html](docs/index.html)です。コードの地図、1つのRactorが通る道筋、崩してはいけない約束があります。GitHubの画面ではHTMLのソースが表示されるので、リポジトリを取ってきて、ブラウザで開いてください。テストや計測の手順は[docs/development.md](docs/development.md)にあります。

## ライセンス

MITです。移植した2つのgemの著作権表示は、それぞれのディレクトリにあります。
