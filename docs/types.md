# 型と、メソッドの説明

> **対象**: このgemを使う人（自分のアプリでRactorを使う人）

クラスとメソッドの説明は、Rubyのソースに英語で書いてあります。引数、戻り値、例外、CRubyとの違い、短い例です。型は各gemの`sig/`にあります。CRubyで動く道具だけで使え、PicoRubyのビルドは要りません。

## 説明を読む

このリポジトリを取ってきて、`rdoc`で`ri`の形にします。

```sh
rdoc --ri --op ri gems/*/mrblib
ri -d ri --no-standard-docs Ractor::Port#send
```

RBSを読むエディタの拡張（Steepなど）なら、補完とホバーに型と説明が出ます。`Ractor`と`Ractor::Port`の型と説明は、rbsに付いてくるCRubyのものが出ます。CRubyと違う所は[CRubyとの違い](cruby.md)を見てください。

## 型で間違いに気づく

アプリの`Steepfile`で、`sig/`を指します。

```ruby
target :app do
  Dir["../picoruby-ractor/gems/*/sig"].each { |dir| signature dir }
  check "app.rb"
end
```

`Ractor::Port`に、通す物の型を書いておくと、違う物を送った行と、受け取った物の使い方の間違いが分かります。

```ruby
port = Ractor::Port.new #: Ractor::Port[Integer]
port << "two"             # エラー: Stringは送れない
port.receive.upcase       # エラー: Integerにupcaseはない
```

ほかに、`receive(timeout:)`が`nil`を返す場合の見落とし、メソッド名やキーワードの書き間違い、`Ractor::TVar`などの共有変数に入れる物の間違いが分かります。知らせが出る行と出ない行の見本は[`test/types/app.rb`](../test/types/app.rb)です。

rbsの版は、`Ractor::Port`の型があるものを使います（3.10以降）。CRubyに新しく入った引数は、rbsの版が追いつくまで、正しく書いても知らせが出ます。例: `timeout:`は、rbs 4.4.1では通り、4.2.0では知らせが出ます。

**型では分からないもの**は、次のとおりです。

| もの | 調べる方法 |
|---|---|
| `value`、`Ractor.receive`、`Ractor.new`の引数の型（どれも`untyped`） | 型が要る所では`Ractor::Port`を使う |
| 送れない物、`move: true`で渡した後の使用、外側の変数の持ち込み | [lint](lint.md)と、実行したときの例外 |
| 環境ごとに使えない物 | [lint](lint.md)と`Ractor.supports?` |
