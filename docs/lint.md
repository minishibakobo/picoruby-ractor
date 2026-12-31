# lint: 環境ごとに使えない書き方を知らせる

> **対象**: このgemを使う人（自分のアプリでRactorを使う人）

同じRactorのコードでも、PC、wasm、CRubyのどこで動かすかで、できることが少し違います。このリポジトリには、違いを書いた時点で知らせるRuboCopのプラグインと、コードの中で分ける`Ractor.supports?`があります。

## 使い方

自分のアプリの`Gemfile`に足します。CRuby 3.1以上とBundlerだけで動きます。PicoRubyも、このリポジトリのビルドも要りません。

```ruby
gem "rubocop-picoruby-ractor", github: "minishibakobo/picoruby-ractor", glob: "lint/*.gemspec", require: false
```

`.rubocop.yml`を書きます。

```yaml
plugins:
  - rubocop-picoruby-ractor

AllCops:
  TargetRubyVersion: 3.4   # PicoRubyの文法に合わせる。書かないと古い文法で読むことがある
  NewCops: disable         # RuboCopのほかの決まりについての案内を出さない

Ractor:
  Enabled: true
  Targets: [linux-shared, wasm]
  Package: app             # アプリなら app、人に配るmrbgemなら gem（厳しくなる）
```

```sh
bundle install
bundle exec rubocop --only Ractor   # Ractorの知らせだけを見る
```

`Targets`には、付属の一覧の名前か、自分のビルドが書いた一覧（`build/名前/ractor_capabilities.json`）のパスを書きます。付属の一覧は次の5つです。PicoRuby `bfe79ff`のものなので、ほかの版を使うときや、入れるgemが違うとき（ソケットを入れていないなど）は、自分のビルドの一覧を書きます。

| 名前 | 環境 |
|---|---|
| `linux-shared` | Linuxの既定の設定（RactorがいくつかのVMに相乗りする）に、ソケットのgemを足したもの |
| `linux` | Linuxで、Ractorごとに1つのVM（`vms: 0`）に、ソケットのgemを足したもの |
| `wasm` | 1スレッドのwasm |
| `esp32` | ESP32。動かして確かめたものではなく、gemの組み合わせから作った |
| `cruby` | CRuby 4.1 |

1つの環境だけ知らせの強さを変えるには、名前の代わりに`{ list: esp32, levels: { raise: warning } }`と書きます。左が下の表のかっこの中の名前、右が強さです。アプリは自分が動かす環境だけ、配るgemは対応をうたう環境を全部書きます。

| 起きること | app | gem |
|---|---|---|
| 必ず例外になる（`raise`） | error | error |
| 例外は出ず、結果が変わる（`differ`） | warning | error |
| 同じVMのRactorを止めることがある（`stall`） | warning | error |
| 例外になるが、`rescue`で受けている（`rescued`） | info | info |
| 重い（`slow`） | info | info |

知らせは1か所に1件で、いちばん重いレベルに環境の名前を添えます。

```
Ractorの中では TCPSocket.new を使えない（問題なし: linux、cruby-4.1／error 必ず例外になる: wasm、esp32）
```

| cop | 見るもの |
|---|---|
| `Ractor/GlobalVariable` | グローバル変数 |
| `Ractor/UnshareableConstant` | 共有できない定数。`ENV`、`ARGV`、`STDOUT`なども |
| `Ractor/Unavailable` | その環境のRactorにないクラスとメソッド、正規表現、`Thread`、`eval`、ファイルの`require` |
| `Ractor/Uncopyable` | IO、ソケット、Proc、Methodを、送る、引数にする、`value`で受け取る。特異メソッドのある物を`value`で受け取る |
| `Ractor/FrozenIdentity` | 渡した凍結オブジェクトの`equal?`、`object_id` |
| `Ractor/LateClassChange` | Ractorを作った後のクラスの変更 |
| `Ractor/ClassChange` | Ractorの中での、クラス、定数、メソッド、クラス変数の変更。ブロック直下の`@x = 1`も |
| `Ractor/UseAfterMove` | `move: true`で渡した後の、その変数の使用 |
| `Ractor/WaitForItself` | `Ractor.current.join`のように、自分自身を待つ |
| `Ractor/WaitInCBlock` | `Hash.new { }`、`Array.new(n) { }`、`sort { }`の中の`receive` |
| `Ractor/ManyRactors` | 個数×1個のメモリが`MaxKilobytes`（既定20 MB）を超える |
| `Ractor/UnknownFeature` | どの一覧にもない名前の`supports?` |

ブロックが名前で呼ぶ、同じファイルのメソッドの中も追います。

## 環境による違いの例

右の5列は、付属の一覧でのlintの答えです。答えはlintに書いてあるのではなく、一覧から決まるので、一覧を替えれば変わります。

| コード | linux | linux-shared | wasm | esp32 | CRuby 4.1 |
|---|---|---|---|---|---|
| グローバル変数を読む | error | error | error | error | error |
| `# frozen_string_literal: true`の下の文字列定数 | error | error | error | error | なし |
| `STDOUT` | なし | なし | なし | なし | error |
| `UDPSocket.new` | なし | なし | error | error | なし |
| `Thread.new { }` | error | error | error | error | なし |
| 凍結した文字列を渡して`equal?` | warning | warning | warning | warning | なし |
| `Hash.new { Ractor.receive }` | なし | warning | error | warning | なし |
| Ractorの中で`String.define_method` | error | error | error | error | error |

## コードを分ける: Ractor.supports?

```ruby
Ractor.new { Ractor.supports?(:socket) ? TCPSocket.new("127.0.0.1", 80) : nil }
```

- `:socket`のように、gemの名前から`picoruby-`や`mruby-`を除いて書きます。ほかに`:thread`、`:file`、`:parallel`（計算が並ぶか）、`:frozen_sharing`、`:checked_moves`（[移動した後の使用がどこでも例外になるか](build.md#moveした後の使用を確かめる)）があります。
- 「Ractorの中で使えるか」を答えます。メインで使えるかではありません。知らない名前は`false`です。
- CRubyにはないメソッドです。CRubyでも動かすコードでは、`cruby/ractor_supports.rb`を読み込みます。
- lintは、`if`、`unless`、`?:`、`&&`、`||`、`return unless`を読みます。`RUBY_ENGINE == "ruby"`も同じように読みます。

## CRubyとの違いを、どこまで知らせるか

このgemをCRuby 4.1.0と207本の小さなプログラムで比べると、34本で結果が違いました（PicoRuby `bfe79ff`、Linuxの既定の設定）。lintはそのうち22本を知らせます。**全部ではないので、知らせがなくても、同じに動くとは言い切れません。**

残りは、次の条件に当たる違いです。

| 条件 | この版での例 |
|---|---|
| 実行したときの値で決まる | 整数が大きくなりすぎると`RangeError`（`2**70`）。`&block`で受けた変数をRactorの中で使うと、ブロックを渡した呼び出しで`Ractor::IsolationError`になる（CRubyでは`nil`） |
| どちらも例外になり、文面や例外のクラスだけが違う | `Ractor.new(foo: 1)`の`unknown keyword`の書き方 |
| クラスそのものを調べる | `Ractor.instance_methods`の中身、`Ractor.current.frozen?` |

下の2つは書き方から分かりますが、プログラムの結果に関わることが少ないので知らせません。

## 限界

**知らせないもの**（分からないので黙る）

- `send`や変数を通した呼び出し、ほかのファイルのメソッド、`obj.foo`の先
- 重い計算がほかのRactorを待たせるかどうか
- 条件しだいで失敗するもの。例: `bfe79ff`では、`YAML.dump`は文字列を含むと失敗し、`Logger.new`、`UNIXSocket.new`、`Regexp.union`も使い方で失敗する
- 外側の変数の持ち込み。付属の一覧のどの環境でも、`Ractor.new`の行ですぐ例外になるので、見ていない

**外れうるもの**

- 一覧はgemのソースを読んで作る。Cの`#if`などは見分けられないことがある
- `Ractor/ClassChange`は、`@x ||= 1`のような、先に値があれば書かない形を見ない。クラスかどうかがファイルから分からない定数も見ない
- `Ractor/UseAfterMove`は、その場で作った文字列、Array、Hashが、すぐ後の文で使われるときだけ分かる
- `Ractor/LateClassChange`は、そのRactorがまだ動いているかまでは分からない
- `ManyRactors`の1個あたりのメモリは、64ビットのLinuxで測った値から決めた。wasmやマイコンの値ではない
- rescueは、何を受けるかまでは見ない
