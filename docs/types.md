# Types and method descriptions

> **For** users of this gem (people who use Ractors in their own apps)

The classes and methods are described in the Ruby source: arguments, return values, exceptions, differences from CRuby, and short examples. The types are in the `sig/` directory of each gem. Tools that run on CRuby are all you need; you do not have to build PicoRuby.

## Reading the descriptions

Clone this repository, and use `rdoc` to make the descriptions readable with `ri`.

```sh
rdoc --ri --op ri gems/*/mrblib
ri -d ri --no-standard-docs Ractor::Port#send
```

`ActiveObject`, `ActorHash` and `Pipeline` are described in the documents of [ractor-sharing](https://github.com/ko1/ractor-sharing) and [ractor-pipeline](https://github.com/ko1/ractor-pipeline), where they come from.

An editor extension that reads RBS, such as the one for Steep, shows the types and descriptions when it completes a name or when you hover over one. For `Ractor` and `Ractor::Port` it shows those of CRuby, which come with rbs. Where this gem differs from CRuby, see [Differences from CRuby](cruby.md).

## Finding mistakes with types

Point to `sig/` in the `Steepfile` of your app.

```ruby
target :app do
  Dir["../picoruby-ractor/gems/*/sig"].each { |dir| signature dir }
  check "app.rb"
end
```

If you write down what goes through a `Ractor::Port`, Steep reports the lines that send something else, and the wrong uses of what you receive.

```ruby
port = Ractor::Port.new #: Ractor::Port[Integer]
port << "two"             # error: a String cannot be sent
port.receive.upcase       # error: an Integer has no upcase
```

It also finds a `receive(timeout:)` whose `nil` you forgot, misspelled methods and keywords, and wrong values for shared variables such as `Ractor::TVar`. [`test/types/app.rb`](../test/types/app.rb) shows lines that are reported and lines that are not.

Use a version of rbs that has the type of `Ractor::Port` (3.10 or later). Arguments that are new in CRuby are reported, even when you write them correctly, until rbs catches up. For example, `timeout:` passes with rbs 4.4.1 and is reported with 4.2.0.

**Types cannot tell you these things.**

| What | How to find it |
|---|---|
| The types of `value`, `Ractor.receive` and the arguments of `Ractor.new` (all are `untyped`) | Use a `Ractor::Port` where the type matters |
| Things that cannot be sent, uses after `move: true`, outer variables brought into a block | [Lint](lint.md), and the exceptions when you run it |
| What does not work on a platform | [Lint](lint.md) and `Ractor.supports?` |
