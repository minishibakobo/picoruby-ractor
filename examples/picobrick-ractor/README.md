# picobrick-ractor: アプリを書き換えずに、Webサーバを速くする

> **対象**: PicoRubyでWebサーバを動かす人。Ractorが何に効くかを、動く物で見たい人

[picobrick](https://github.com/minishibakobo/picobrick)は、PicoRubyで書かれた小さなWebサーバです。このディレクトリのmrbgem（`picoruby-picobrick-ractor`）をビルドに1行足すと、同じアプリが、接続ごとに1つのRactorで動きます。picobrickのソースも、アプリのソースも変えません。

| 毎秒の件数、つないだままの32接続 | picobrickだけ | gemを足す |
|---|---|---|
| 短い返事 | 14,656 | **66,571** |
| JSONを作って返す | 2,946 | **7,959** |

重い計算を頼む人が2人いるとき、ほかの人が短い返事を待つ時間は、中央値で28.6ミリ秒から0.05ミリ秒になりました。[条件とほかの数字](#計測)は下にあります。

## 足す

自分のbuild configで、picobrickの行の下に足して、ビルドし直します。

```ruby
conf.gem github: 'minishibakobo/picobrick', path: 'mrbgems/picobrick-bin', checksum_hash: 'e048f5dd9bdf3a4f8c8ebeedeb37f785e8b176f2'
conf.gem gemdir: "/path/to/picoruby-ractor/examples/picobrick-ractor"   # 足す行
```

`Picobrick::Server`、Rackのハンドラ（`Rackup::Handler::Picobrick`）、`picobrick`コマンドのどれから始めても効きます。Ractorとソケットのgemは、この1行で一緒に入ります。ビルドにOpenSSLの開発用ファイルが要ります（Ubuntuなら`libssl-dev`）。

`conf.picoruby`は`conf.picoruby(alloc_estalloc: false)`と書くのをすすめます。書かないと、PicoRuby `bfe79ff`では、全部のRactorが、大きさの決まった1つのメモリを取り合います。

確かめたのは、64ビットのLinux、PicoRuby `bfe79ff`、picobrick `e048f5d`（0.2.0）の組み合わせです。開き直すファイルの中身が違うpicobrickでは、黙って壊れないように、ビルドがエラーで止まります。

## 見本を動かす

このリポジトリの[動かす](../../README.md#動かす)の用意をしたら、PicoRubyのディレクトリでビルドします。

```sh
RACTOR_WEB=1 RACTOR_TARGET=web MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
cd ../picoruby-ractor/examples/picobrick-ractor
../../../picoruby/build/web/bin/picoruby app.rb 8080 &
../../../picoruby/build/web/bin/picoruby watch.rb 8080
kill %1
```

[app.rb](app.rb)は、すぐ返す`/`と、素数を数える`/primes`のあるふつうのpicobrickのアプリです。[watch.rb](watch.rb)は、2人が`/primes`を頼み続ける横で、`/`の返事を待つ時間を測ります。

```
/        half of the answers within 0.3 ms, the slowest after 0.4 ms
```

`RACTOR_WEB=tasks RACTOR_TARGET=web-tasks`でビルドすると、このgemを足さないpicobrickになります。同じことをすると、半分が23ミリ秒、いちばん遅い返事が32ミリ秒でした。

| ファイル | 内容 |
|---|---|
| [app.rb](app.rb) | `Picobrick::Server`のアプリ |
| [config.ru](config.ru) | Rackのアプリ。`picobrick -p 8080 config.ru`で動かす |
| [visits.rb](visits.rb) | 全部の接続で1つの数を増やす |
| [watch.rb](watch.rb) | 重い処理の横で、返事を待つ時間を測る |

## 外側の変数を使うアプリ

Ractorは、後から変わるかもしれない物を共有できません。アプリがそういう物を使っていると、サーバは起動した時に理由を1行出し、もとのpicobrickと同じTaskで動きます。結果は変わりませんが、速くもなりません。

```ruby
visits = 0
app = ->(request) { visits += 1; [200, {}, "#{visits}\n"] }
Picobrick::Server.new(app: app).start
# picobrick: a Task for each connection, not a Ractor: cannot make a shareable Proc because the outer variable 'visits' may be reassigned.
```

速くするには、次のように書き換えます。

| アプリが使う物 | 書き換え方 |
|---|---|
| 外側の変数の文字列、配列、Hash | 変えない物なら、`TABLE = Ractor.make_shareable(...)`と定数にする |
| 接続どうしで一緒に変える物 | `Ractor::TVar`か`Ractor::LockHash`（`picoruby-ractor-sharing`）。見本は[visits.rb](visits.rb) |
| `@name`のようなインスタンス変数（トップレベルでも） | 定数にする。変数を持つ物をアプリにするなら、`Ractor.make_shareable(app)`で凍結して渡す |
| `method(:name)` | `->(request) { name(request) }` |

## 動かない書き方

次の条件に当たるルートは、gemを足すと500になります。理由は標準エラーに出ます。起動した時には分からないので、足した後で全部のルートを一度ずつ呼んでください。

| 条件 | PicoRuby `bfe79ff`での例 | 代わりに |
|---|---|---|
| メインのRactorだけが読める | `$name`、`ENV`、中まで凍結していない定数（`NAME = "bob"`、`USERS = { ... }`）、そういう値の入ったクラスのインスタンス変数 | `Ractor.make_shareable`した定数にする |
| Ractorの中で使えないgemを呼ぶ | 正規表現、`Dir` | `start_with?`、`split`、`include?`など。[足せるgem](../../docs/build.md#cのgemをractorの中で使う)もある |
| Ractorの中でTaskを作る | `Task.new`、`Thread.new` | `Ractor.new` |
| 凍結したアプリが自分の変数を書き換える | `call`の中の`@count += 1` | `Ractor::TVar` |

トップレベルのメソッド、自分のクラス、`JSON`、`File.read`は、そのまま使えます。

## 計測

2026年12月31日、4コアのLinux（x86_64）の仮想マシン、PicoRuby `bfe79ff`。サーバに3コア、測る側（wrk）に1コア。どちらも同じビルドの設定で、違いはこのgemの有無だけです。2秒を5回測った中央値で、かっこの中は最小と最大です。機械や版が変われば変わるので、大きさの目安として読んでください。

| 毎秒の件数 | picobrickだけ | gemを足す |
|---|---|---|
| 短い返事、32接続 | 14,656（13,885〜15,314） | 66,571（55,281〜69,167） |
| 同、Rackのアプリ（`config.ru`） | 10,912（10,681〜11,137） | 38,006（33,807〜43,559） |
| JSONを作って返す、32接続 | 2,946（2,900〜3,003） | 7,959（6,775〜9,071） |
| 短い返事、1件ごとに新しい接続、16人 | 340（335〜341） | 14,477（14,165〜15,515） |
| 短い返事、1接続だけ | 401（369〜468） | 15,665（15,524〜16,098） |
| JSONを作って返す、1接続だけ | 311（259〜548） | 2,851（2,757〜2,920） |
| JSONを作って返す、32接続、サーバが1コア | 2,905（2,860〜2,980） | 2,838（2,823〜2,944） |
| 全員が1つの数を増やす（`TVar`）、32接続 | 12,872（12,272〜13,719） | 45,229（42,028〜54,398） |
| 外側の変数に2,000件の表、1件ごとに新しい接続、16人 | 337（337〜339） | 2,575（2,493〜2,958） |
| 同、表を定数に | 338（337〜342） | 26,488（19,975〜30,642） |

| 重い計算を頼む人の横で、短い返事を待つ時間（ミリ秒） | picobrickだけ | gemを足す |
|---|---|---|
| 2人、中央値 | 28.6（28.5〜28.6） | 0.05（0.05〜0.06） |
| 2人、遅い1% | 37.1（31.7〜38.7） | 0.28（0.24〜0.31） |
| 8人、中央値 | 98.2（97.9〜102） | 12.2（12.2〜12.2） |
| 8人、遅い1% | 103（102〜110） | 12.4（12.4〜23.4） |

| メモリ（PSS、MB） | picobrickだけ | gemを足す |
|---|---|---|
| 起動した直後 | 4.3（4.3〜4.34） | 5.02（5.01〜5.03） |
| 待っている接続が500本 | 8.75（8.75〜8.78） | 10.2（10.2〜10.2） |

- **1コアでは速くなりません。** 重い返事を分け合うコアがないためです。
- **外側の変数の大きな表は、接続のたびに写ります。** 定数にすると写りません。
- **計算を頼む人がコアの数を超えると、短い返事も順番を待ちます。** それでも8分の1ほどでした。
- picobrickだけの1接続が遅いのは、メインのVMがソケットを約4ミリ秒ごとに見るためです。新しい接続が毎秒約340件で止まるのは、10ミリ秒ごとに見に行くためです。

測り直すには`rake speed:picobrick`を使います。

## 開き直している所

[mrblib/picobrick_ractor.rb](mrblib/picobrick_ractor.rb)だけです。`Picobrick::Server#accept_loop`を置き換えます。

1. アプリを、ほかのRactorへ渡せる形にする。できなければ、もとの`accept_loop`を呼ぶ
2. 待ち受けのRactorを1つ作り、ソケットを`move: true`で渡す
3. 接続が来るたびに、そのRactorが新しいRactorを作り、接続を渡す。読み書きは、picobrickの`serve`がする

ほかに、同時に来た接続の待ち行列を5本から1,024本に増やし、picobrickの定数を凍結します。

## 限界

PicoRuby `bfe79ff`とpicobrick `e048f5d`の組み合わせで確かめたものです。

| | picobrickだけ | gemを足す |
|---|---|---|
| つないだままの接続が1,000本を超える | 新しい接続を落とす | 1,500本でも答えた |
| 行の途中まで送って止まった接続がある | 1本でCPUを1コア使い切る | 使わない |
| `keep_alive_timeout` | 効かない | 効かない |
| Ctrl+C | 止まらない | 止まらない。`kill`で止める |
| `shutdown`した後の、つないだままの接続 | 次の返事で切れる | 相手が切るか、`max_keep_alive_requests`まで続く |

止まった接続は切れずに残ります。外に公開するなら、前に置くサーバなどで時間を切ってください。
