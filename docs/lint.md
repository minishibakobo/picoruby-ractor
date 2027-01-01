# Lint: find what does not work where you run it

> **For** users of this gem (people who use Ractors in their own apps)

The same Ractor code can do slightly different things on a PC, on wasm and on CRuby. This repository has a plugin for RuboCop that reports the differences while you write, and `Ractor.supports?`, with which your code can choose what to do.

## How to use it

Add this to the `Gemfile` of your app. CRuby 3.1 or later and Bundler are all you need. You do not need PicoRuby or a build of this repository.

```ruby
gem "rubocop-picoruby-ractor", github: "minishibakobo/picoruby-ractor", glob: "lint/*.gemspec", require: false
```

Write a `.rubocop.yml`.

```yaml
plugins:
  - rubocop-picoruby-ractor

AllCops:
  TargetRubyVersion: 3.4   # the syntax of PicoRuby. Without it, RuboCop may read the code as an older Ruby
  NewCops: disable         # no notes about the other rules of RuboCop

Ractor:
  Enabled: true
  Targets: [linux-shared, wasm]
  Package: app             # app for an app, gem for an mrbgem that others use (stricter)
```

```sh
bundle install
bundle exec rubocop --only Ractor   # shows only what is about Ractors
```

`Targets` takes the names of lists that come with the plugin, or the path of a list that your own build wrote (`build/NAME/ractor_capabilities.json`). There are five lists. They are for PicoRuby `bfe79ff`, so if you use another version or other gems (a build without sockets, for example), give the list of your own build.

| Name | Platform |
|---|---|
| `linux-shared` | Linux with the default settings (the Ractors share a few VMs), and the socket gem |
| `linux` | Linux with a VM for each Ractor (`vms: 0`), and the socket gem |
| `wasm` | wasm with one thread |
| `esp32` | ESP32. Made from the set of gems, not checked by running it |
| `cruby` | CRuby 4.1 |

To change how severe the reports are for one platform, write `{ list: esp32, levels: { raise: warning } }` instead of its name. The left side is a name in parentheses in the table below, and the right side is the severity. For an app, list only the platforms that you run it on. For a gem that others use, list all the platforms that you say it supports.

| What happens | app | gem |
|---|---|---|
| It always raises an exception (`raise`) | error | error |
| It raises nothing, but the result is different (`differ`) | warning | error |
| It may stop the other Ractors in the same VM (`stall`) | warning | error |
| It raises an exception, and a `rescue` handles it (`rescued`) | info | info |
| It is costly (`slow`) | info | info |

You get one report for each place, with the most severe level and the names of the platforms.

```
TCPSocket.new cannot be used inside a Ractor (fine: linux, cruby-4.1; error, always raises: wasm, esp32)
```

| Cop | What it looks at |
|---|---|
| `Ractor/GlobalVariable` | Global variables |
| `Ractor/UnshareableConstant` | Constants that cannot be shared, also `ENV`, `ARGV`, `STDOUT` and so on |
| `Ractor/Unavailable` | Classes and methods that Ractors on that platform do not have, regular expressions, `Thread`, `eval`, `require` of a file |
| `Ractor/Uncopyable` | Sending an IO, a socket, a Proc or a Method, passing one as an argument, or receiving one with `value`. Receiving an object that has singleton methods with `value` |
| `Ractor/FrozenIdentity` | `equal?` and `object_id` on a frozen object that was passed |
| `Ractor/LateClassChange` | Changes to a class after a Ractor was created |
| `Ractor/ClassChange` | Changes to classes, constants, methods and class variables inside a Ractor. Also `@x = 1` directly in the block |
| `Ractor/UseAfterMove` | Uses of a variable after it was passed with `move: true` |
| `Ractor/WaitForItself` | A Ractor that waits for itself, as in `Ractor.current.join` |
| `Ractor/WaitInCBlock` | `receive` inside `Hash.new { }`, `Array.new(n) { }` and `sort { }` |
| `Ractor/ManyRactors` | The number of Ractors times the memory for one is more than `MaxKilobytes` (20 MB by default) |
| `Ractor/UnknownFeature` | `supports?` with a name that is in none of the lists |

The lint also follows calls by name from the block into methods in the same file.

## Examples of differences between platforms

The five columns on the right are the answers of the lint with the lists that come with it. The answers are not written in the lint. They come from the lists, so with another list you get other answers.

| Code | linux | linux-shared | wasm | esp32 | CRuby 4.1 |
|---|---|---|---|---|---|
| Reading a global variable | error | error | error | error | error |
| A string constant under `# frozen_string_literal: true` | error | error | error | error | none |
| `STDOUT` | none | none | none | none | error |
| `UDPSocket.new` | none | none | error | error | none |
| `Thread.new { }` | error | error | error | error | none |
| `equal?` on a frozen string that was passed | warning | warning | warning | warning | none |
| `Hash.new { Ractor.receive }` | none | warning | error | warning | none |
| `String.define_method` inside a Ractor | error | error | error | error | error |

## Choosing in your code: Ractor.supports?

```ruby
Ractor.new { Ractor.supports?(:socket) ? TCPSocket.new("127.0.0.1", 80) : nil }
```

- Use the name of the gem without its `picoruby-` or `mruby-`, as in `:socket`. There are also `:thread`, `:file`, `:parallel` (whether computations run at the same time), `:table` (`Ractor::Table`), `:frozen_sharing` and `:checked_moves` ([whether every use after a move raises](build.md#checking-for-uses-after-a-move)).
- It answers whether something works inside a Ractor, not whether it works in the main one. For a name that it does not know, it answers `false`.
- CRuby does not have this method. If your code also runs on CRuby, load `cruby/ractor_supports.rb`.
- The lint understands `if`, `unless`, `?:`, `&&`, `||` and `return unless`. It understands `RUBY_ENGINE == "ruby"` in the same way.

## How many of the differences from CRuby it reports

When we compared this gem with CRuby 4.1.0 on 207 small programs, 34 gave a different result (PicoRuby `bfe79ff`, the default settings of Linux). The lint reports 22 of them. **That is not all, so code without a report may still behave differently.**

The rest are differences that meet one of these conditions.

| Condition | Examples in this version |
|---|---|
| It depends on values at run time | An integer that gets too large raises `RangeError` (`2**70`). Using a variable from `&block` inside a Ractor raises `Ractor::IsolationError` when the call has a block (in CRuby it is `nil`) |
| Both raise, and only the message or the class of the exception differs | The way `Ractor.new(foo: 1)` words its `unknown keyword` |
| The code examines the class itself | What `Ractor.instance_methods` contains, `Ractor.current.frozen?` |

The last two could be found in the code. They rarely matter for the result of a program, so the lint does not report them.

## Limits

**What it does not report** (it cannot tell, so it says nothing)

- Calls through `send` or a variable, methods in other files, and where `obj.foo` leads
- Whether heavy computation makes other Ractors wait
- Things that fail only under some conditions. For example, in `bfe79ff`, `YAML.dump` fails with a string in the data, and `Logger.new`, `UNIXSocket.new` and `Regexp.union` fail depending on how you use them
- Outer variables brought into a block. On every platform in the lists, the line with `Ractor.new` raises at once, so the lint does not look for them

**Where it may be wrong**

- The lists are made by reading the source of the gems. Conditions such as `#if` in C cannot always be told apart
- `Ractor/ClassChange` does not look at code that writes only when there is no value yet, such as `@x ||= 1`. It does not look at constants either, if the file does not show whether they are classes
- `Ractor/UseAfterMove` works only when a string, an Array or a Hash that was made on the spot is used in the statements right after
- `Ractor/LateClassChange` cannot tell whether the Ractor is still running
- The memory for one Ractor in `ManyRactors` comes from measurements on 64-bit Linux. It is not that of wasm or of microcontrollers
- It does not look at what a rescue handles
