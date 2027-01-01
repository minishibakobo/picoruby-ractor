# picoruby-ractor

> **For** people who want to use `Ractor` in a PicoRuby program. To change this gem itself, go to [Development](#development).

This library (an mrbgem) gives PicoRuby a `Ractor` that is written the same way as in CRuby 4.1. Use it to spread heavy computation over several cores, or to serve many connections at the same time. It is for the PicoRuby that runs on mruby. The one that runs on mruby/c (FemtoRuby) is [not supported](#where-it-runs).

```ruby
require 'ractor'

def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)

ractors = [20, 21, 22, 23].map { |n| Ractor.new(n) { |x| fib(x) } }
p ractors.map(&:value)   # => [6765, 10946, 17711, 28657]
```

The block given to `Ractor.new` starts running at once. On a machine with 4 cores, the four computations run at the same time. `value` waits for a Ractor to finish and returns its result.

You can also send work to a Ractor that is already running.

```ruby
counter = Ractor.new do
  words = 0
  while (line = Ractor.receive)   # waits for a message; nil ends the loop
    words += line.split.size
  end
  words
end

["hello world", "good morning ruby"].each { |line| counter << line }
counter << nil
p counter.value   # => 5
```

There are three rules to remember.

- Methods and classes work inside the block as they are, like `fib` above.
- Strings and arrays in outer variables cannot be used directly (you get a `Ractor::IsolationError`). Pass them as arguments or with `<<`, and the Ractor gets a copy.
- An exception raised in the block becomes a `Ractor::RemoteError` where you call `value`.

**This is a prototype.** There are no versioned releases, and both the classes and the way you use them may change. This page and `docs/` describe the gem together with PicoRuby `bfe79ff`. We ran the tests with the gem of this commit on Linux (x86_64). The results for 32-bit Linux, wasm, macOS and the ESP32-S3, the comparison with CRuby and the measurements are from a slightly older version of the gem.

## What it is good for

- **Splitting heavy computation, such as summing up logs or converting images.** With 4 cores, it is about 2 to 4 times as fast as the same PicoRuby program without the split. As a starting point, split the work into as many parts as you have cores, and try it on parts that take tens of milliseconds or more. `Task` and `Thread`, which PicoRuby already has, do not make computation faster.
- **Serving many connections at the same time, in a web server or over WebSocket.** With 1,000 waiting Ractors, the whole process takes about 8 MB. With the Ractors of CRuby 4.1.0 it takes about 54 MB.
- **Computing in the background while the foreground stays responsive.**

In these cases, something else fits better.

- **You wait for a few dozen things and compute little**: the `Task` that PicoRuby already has is enough. [Which one to use](docs/guide.md) shows where the line is.
- **Raw computing speed matters most**: when neither of them splits the work, CRuby is about 2 times as fast at simple arithmetic, and about 10 times as fast at work that mostly reads JSON.

## Where it runs

| Platform | What we checked |
|---|---|
| Linux (x86_64) | All tests pass |
| Browsers and Node.js (wasm) | All tests that can run on wasm pass. It has one thread by default, so computation does not get faster |
| ESP32-S3 (QEMU) | The examples run. One or two [tests do not pass](esp32/README.md#things-to-watch-out-for). Not tried on a real board |
| macOS (Apple silicon) | All tests pass on 27.3.1. The socket gem has not been tried |
| Windows | Not tried |
| Raspberry Pi Pico 2 W (RP2350) | The firmware [builds](rp2350/README.md). Whether it passes its check on a board is not known yet |
| Raspberry Pi Pico (RP2040) | Does not work. The part that adapts the gem to this board (its port) does not exist |

**The PicoRuby that runs on mruby/c (FemtoRuby) is not supported.** This gem relies on each VM having its own memory and its own classes. Where VMs share them, and nothing protects them from being used at the same time, VMs cannot safely run in parallel. This is the case for the mruby/c in PicoRuby `bfe79ff`. Support for it is future work.

## Try it

These are the steps for Linux and macOS. For wasm, see [Building](docs/build.md#wasm); the ESP32-S3 and the RP2350 have steps of their own ([ESP32-S3](esp32/README.md), [RP2350](rp2350/README.md)).

You need Git, CRuby (we used 3.3) and a C compiler (GCC on Linux, the Xcode command line tools on macOS). On Ubuntu, this installs them all (checked on 24.04).

```sh
sudo apt-get install git ruby rake gcc make
```

Put this repository and PicoRuby side by side, and build. The downloads come to about 1 GB in total, and the build takes about a minute on a machine with 4 cores.

```sh
git clone https://github.com/minishibakobo/picoruby-ractor
git clone https://github.com/picoruby/picoruby
cd picoruby
git checkout bfe79ff14051f0820415361abd3821a69392cfed   # the version we checked
git submodule update --init --recursive --depth 1
MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
build/ractor/bin/picoruby ../picoruby-ractor/examples/01_first.rb
```

If it starts with `6765` and `[2, 4, 6]`, it works. The error messages after that come from exceptions that the example raises on purpose. To run your own program, put its file name in the last line. There are more examples in [examples/](examples). A larger one is [picobrick-ractor](examples/picobrick-ractor), which speeds up the web server [picobrick](https://github.com/minishibakobo/picobrick) without any change to your app.

## Add it to your own build

PicoRuby is built with the gems that are listed in a Ruby file, the build config. In the steps above, that is `build_config/host.rb`. If you have a build config of your own, add this line where the `conf.gem` and `conf.gembox` lines are, and build again. We have not tried any PicoRuby other than `bfe79ff`.

```ruby
conf.gem gemdir: "/path/to/picoruby-ractor/gems/picoruby-ractor"
```

Start your program with `require 'ractor'`. How many Ractors run at the same time and how they use memory can be set, as [Building](docs/build.md) explains, but most programs do not need it.

## Main limits

The limits of CRuby's Ractors apply here too. For example, a Ractor cannot read global variables, or constants that hold something that can be changed, such as `LIST = ["a"]`. Written as `LIST = Ractor.make_shareable(["a"])`, the constant can be read.

These are the ones you are likely to meet first.

- A Ractor cannot create a `Task` or a `Thread` (you get a `Ractor::Error`). Use `Ractor.new` instead.
- Do not wait with `receive` or `value` inside the block of `Array.new(n) { }`, `Hash.new { }` or `sort { }`. Other Ractors may stop as well. Inside `each` or `map` you can wait.
- By default, even an object frozen with `make_shareable` is copied each time you pass it. Passing a large table many times is slow.
- To create hundreds of Ractors, create them from inside a Ractor. At the top level of the program (in the main Ractor), one `Ractor.new` can take several milliseconds. For just a few, this does not matter.
- To use sockets inside a Ractor, you need [a build with one more gem](docs/build.md#sockets-and-web-servers).

What meets one of the conditions below cannot be used inside a Ractor. In the main Ractor it works as usual. The names are examples from `bfe79ff`, not a full list.

| Condition | Examples |
|---|---|
| The C code of the gem assumes that a program has only one Ruby VM | `Regexp` and regular expression literals, `Task::Queue`, `Mutex` |
| The gem is written in C and is not yet registered as safe for Ractors | `Dir`, `eval`. You can [add a gem that you have checked](docs/build.md#use-a-gem-with-c-code-inside-ractors) in the build config |

To find out whether something can be used, ask `Ractor.new { Ractor.supports?(:regexp) }.value`, with the name of the gem without its `picoruby-` or `mruby-` (`Regexp` is in `picoruby-regexp`). The full list of differences is in [Differences from CRuby](docs/cruby.md).

## The gems in this repository

You only need the first one. The build under [Try it](#try-it) has the first four. In your own build, [add the ones you use](docs/build.md#add-the-other-gems).

| Gem | What it gives you |
|---|---|
| `picoruby-ractor` | `Ractor` itself |
| `picoruby-ractor-sharing` | `TVar`, `LockVar`, `LockHash` and `KeyLockHash`, which share values safely between Ractors |
| `picoruby-ractor-active-object` | `ActiveObject`, `ActorHash` and `Future`, for objects that live in a Ractor of their own |
| `picoruby-ractor-pipeline` | `Pipeline`, which connects stages that run in parallel |
| `picoruby-ractor-socket` | Sockets that work inside Ractors |

The classes of `active-object` and `pipeline` are not written here. These two gems build in [ractor-sharing](https://github.com/ko1/ractor-sharing) and [ractor-pipeline](https://github.com/ko1/ractor-pipeline) by Koichi Sasada, without any change. The first build that uses them downloads them from GitHub. [Building](docs/build.md#the-gems-that-a-build-downloads) says which versions, and how to build without a network. `sharing` is new code with the same interface as ractor-sharing.

## Learn more

| You want to know | Page |
|---|---|
| Whether to use a Fiber, a Task or a Ractor, and what to watch out for in a server | [Which one to use](docs/guide.md) |
| Whether code for CRuby works as it is | [Differences from CRuby](docs/cruby.md) |
| Whether your code has something that does not work, or works differently from CRuby | [Lint](docs/lint.md) |
| What each method does, and how types can find mistakes | [Types and method descriptions](docs/types.md) |
| The build settings, the other gems, wasm | [Building](docs/build.md) |
| How to choose the number of VMs and the memory settings | [What the settings change](docs/design.md) |
| The numbers for speed and memory | [Measurements](docs/benchmarks.md) |

## Development

If you want to change this gem, start at [docs/index.html](docs/index.html). It has a map of the code, the path that a Ractor takes through it, and the rules that must not be broken. GitHub shows the source of an HTML file, so clone the repository and open the page in a browser. How to run the tests and the measurements is in [docs/development.md](docs/development.md).

## License

This repository is under the [MIT License](LICENSE).

A build also contains code by others, which is not in this repository. If you add `active-object` or `pipeline`, PicoRuby is built with [ractor-sharing](https://github.com/ko1/ractor-sharing) or [ractor-pipeline](https://github.com/ko1/ractor-pipeline), both by Koichi Sasada and both under the MIT License. The build downloads each of them together with its license.

The two patches, in `patches/` (for mruby) and `esp32/` (for R2P2-ESP32), quote a few lines of the files that they change. Both of those projects are under the MIT License.
