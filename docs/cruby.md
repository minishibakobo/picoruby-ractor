# CRubyのRactorとの違い

> **対象**: このgemを使う人（自分のアプリでRactorを使う人）

CRubyと同じ書き方になるように作っています。どこまで同じかは、このgem、PicoRuby、CRubyのどれが変わっても変わります。ここに書くのは、少し前のこのgemとPicoRuby `bfe79ff`を、CRuby 4.1.0と比べた結果です（Linux、既定の設定）。自分のコードがこの違いに当たるかは、[lint](lint.md)で調べます。

この組み合わせでは、クラスとメソッドの顔ぶれは、`Ractor.supports?`を足したほかは同じです。

| 確かめたもの | 同じ結果 |
|---|---|
| 引数、戻り値、例外、受け渡しを1つずつ調べる小さなプログラム | 207本中173〜174本（実行のたびに結果が変わるものが1本ある） |
| CRuby付属のRactorのテスト（`bootstraptest/test_ractor.rb`） | 216件中133件（同じ動かし方で、CRuby自身は210件） |

## 書き方は同じで、動きが違う

違いの多くは、次の2つの作りから来ます。

- **Ractorはメインと別のVMで動き、物を写して渡す。** 既定では同じ物を指し合わず、写し方のない物は渡せない
- **クラスは、Ractorが使うときにコードを読んで写し、凍結する。** 写した後の変更は届かず、コードから見つからないメソッドは写らない

この版で確かめた違いです。

| 場面 | CRuby | picoruby-ractor |
|---|---|---|
| 凍結した物や`make_shareable`した物を渡す | 同じ物を共有する | 中身が同じ写しになる。`equal?`は`false`。大きな文字列と表は[共有する設定](design.md#凍結した中身の共有)もある |
| `Range`の子クラスのオブジェクトを渡す | 子クラスのまま届く | ただの`Range`として届く |
| `value`で受け取る | 写さずに渡る | 写しになる。`IO`と、`Ractor.shareable_proc`などで作っていない`Proc`は返せない（`Ractor::Error`）。特異メソッドは、例外も出ずに外れる |
| Ractorの中でよそのクラスを変える | `Ractor::IsolationError` | `FrozenError` |
| Ractorが動き始めた後で、メインがクラスを変える | 動いているRactorにも届く | 届かない |
| 組み込みのクラスに足したメソッドを、`obj.send(name)`のように変数の名前でだけ呼ぶ | 呼べる | 見つからないことがある。コードに出てくる名前を手がかりに写すため |
| Ractorの中で`ENV`を読む | 読める | `Ractor::IsolationError`。要る値を引数で渡す |
| Ractorの中で`STDOUT`、`STDERR`を読む | `Ractor::IsolationError` | 読める |
| `move: true`で渡した物を要素に持つ配列の`uniq` | 4.1.0では`NoMethodError`（3.3.6では例外にならない） | 要素が少ないと例外にならず、渡した物も要素に残る。後でその要素のメソッドを呼ぶと`Ractor::MovedError`。要素が多ければ（40個で確認）、`uniq`が`Ractor::MovedError`になる |
| Cで書かれたメソッドに渡したブロック（`Array.new(1) { }`など）の中で、ほかのRactorを`join`か`value`で待つ | 待つ | 相手が別のVMなら待つ。同じVMなら進めないので`Ractor::Error` |
| 自分自身に`join`する | 止まる | 例外になる |
| Ractorの中の`require` | 読み込む | 組み込んだgemと、メインがRactorを作る前に読み込んだファイルなら何もしない（`false`）。ほかは`LoadError` |
| `Ractor.new`のブロックの中で、その場の`return`を使う | `LocalJumpError` | 既定では同じ。Ractorごとに1つのVM（`vms: 0`）では、例外にならず、その値で終わる。どちらでも動くように`next`を使う |
| `# frozen_string_literal: true` | 効く | 効かない（PicoRuby `bfe79ff`で確認）。文字列の定数には`.freeze`を付ける |

`move: true`で渡した物は、CRubyと同じように、配列やインスタンス変数に残した参照から使っても例外になります。例外のクラスは、メソッドを呼べば`Ractor::MovedError`、Cで書かれたメソッドに渡せば`TypeError`です。例外にならないのは次の場合です。

- `[*list]`のように、中身を見ずに並べ直すだけの書き方。CRubyも同じで、要素に残った物を使えば例外になる
- `rows.each { |id, name| }`のように、渡した配列をブロックの引数で分ける書き方。CRuby 4.1.0も同じで、`name`は`nil`になり、`id`は使うと例外になる
- [速さを優先する設定](build.md#moveした後の使用を確かめる)でビルドしたとき。残した参照が、空の文字列や配列として扱われることがある

## Ractorの中で使えないもの

CRubyのRactorと同じ制限のほかに、次の条件に当たるものが使えません。例は、付属の設定（`build_config/host.rb`）でビルドしたときのものです。

| 条件 | 使うとどうなるか | 例 |
|---|---|---|
| Cのコードが、全体で1つしかない`static`変数に、VMの物を覚えている | `Ractor::Error` | `picoruby-regexp`（`Regexp`。クラスとキャッシュを1つのVMの分だけ持つ）、`mruby-task`（`Task::Queue`と、それを使う`Mutex`） |
| Cで書かれたgemで、Ractorで使ってよいgemの一覧に入っていない | `Ractor::Error`か`NoMethodError` | `mruby-dir`（`Dir`）、`mruby-eval`（`eval`）。`Dir`は1つ目の条件に当たらず、[足す](build.md#cのgemをractorの中で使う)と使えた。`eval`は足して試していない |
| そのビルドのPicoRubyに入っていない | `NoMethodError`など | `Refinement`、`Rational` |

- `Task`と`Thread`は、Ractorの中では作れません。`Ractor::Error`になります。代わりにRactorを作ります。
- Rubyだけで書かれたgemは使えます。
- メインでは、どれもふだんどおり使えます。

プログラムの中で調べるには、`Ractor.supports?`を使います。

```ruby
Ractor.new { Ractor.supports?(:regexp) }.value   # => false
```
