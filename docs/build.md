# Building

> **For** users of this gem (people who use Ractors in their own apps)

The first steps are in the [README](../README.md#try-it). This page is for changing the settings, and for wasm.

The commands assume that you are in the PicoRuby working tree, with this repository next to it. The names of the settings, their defaults and the way gems are treated are those of this commit. The PicoRuby that we checked is `bfe79ff14051f0820415361abd3821a69392cfed`.

## Settings

In most cases you do not need to change anything. The settings decide things such as the number of VMs that Ractors live in (a VM is what runs the Ruby code) and how moved objects are checked. You write them in the build config like this.

```ruby
conf.gem(gemdir: "/path/to/picoruby-ractor/gems/picoruby-ractor") { |g| g.ractor vms: 4 }
```

| Name | Environment variable | Meaning | If you leave it out |
|---|---|---|---|
| `vms:` | `RACTOR_VMS` | The number of VMs that Ractors live in, which is also how many computations run at the same time. The limit comes from the number of VMs that mruby-task can handle, and is 7 with the defaults of `bfe79ff`. `0` gives each Ractor its own, and `:cores` makes as many as there are usable cores | `:cores` on PCs and Linux, 1 on single-threaded wasm, 0 on wasm with threads and on microcontrollers |
| `moved:` | `RACTOR_MOVED` | `:checked` or `:fast`: [how thoroughly](#checking-for-uses-after-a-move) uses after `move: true` are found | `:checked`: any reference that is left raises an exception |
| `gems:` | | The names of more gems with C code that Ractors may use | |

- If you set something in both the build config and the environment, the build config wins. [What the settings change](design.md) explains the difference between `vms: 0` and `vms: 4`.
- The `build_config/host.rb` in this repository is set with environment variables. They are listed at the top of the file, with others such as `RACTOR_BITS=32`, which makes a 32-bit build.
- When you change a setting, give the build its own output directory with `RACTOR_TARGET=name`. In the same directory, parts built with the old setting may remain.

## The gems that a build downloads

`picoruby-ractor-active-object` and `picoruby-ractor-pipeline` build in gems by Koichi Sasada, which are not in this repository. A build that has one of them gets its gem with Git at the commit below, keeps it in `build/repos/` of PicoRuby, and compiles its files without any change. Later builds use what is there and do not download it again.

| Gem in this repository | What it builds in | Commit | Variable |
|---|---|---|---|
| `picoruby-ractor-active-object` | [ko1/ractor-sharing](https://github.com/ko1/ractor-sharing), only `active_object` and `actor_hash` | `801f3f1572a4` | `RACTOR_SHARING_DIR` |
| `picoruby-ractor-pipeline` | [ko1/ractor-pipeline](https://github.com/ko1/ractor-pipeline) | `e0dfbdc394ef` | `RACTOR_PIPELINE_DIR` |

If the machine that builds cannot reach GitHub, get the gems on one that can, and name their directories with the variables.

```sh
git clone https://github.com/ko1/ractor-sharing && git -C ractor-sharing checkout 801f3f1572a4
git clone https://github.com/ko1/ractor-pipeline && git -C ractor-pipeline checkout e0dfbdc394ef
RACTOR_SHARING_DIR=/path/to/ractor-sharing RACTOR_PIPELINE_DIR=/path/to/ractor-pipeline MRUBY_CONFIG=... rake all
```

Both gems are under the MIT License. If you distribute your build, include their `LICENSE.txt` files.

## Checking for uses after a move

After you pass something with `move: true`, the sender can no longer use it. With `moved: :checked` (the default), you get an exception even when you use it through a reference that is left in an array, a Hash, an instance variable or a block. (As in CRuby, [some code does not raise](cruby.md#same-code-different-behavior).)

```ruby
lines = ["a log line".dup]
port.send(lines[0], move: true)
lines.join("\n")   # TypeError. With moved: :fast, you get an empty line
```

What this costs depends on how the build stores values.

- `MRB_WORD_BOXING`, which PicoRuby's own configs for the host and for microcontrollers use: nothing. The type is in the object itself.
- `MRB_NO_BOXING`: each message that moves a String, an Array, a Hash or the like looks through the objects of the sender's VM once and corrects the references that are left. The more objects the VM has, the longer a move takes. Three kinds of references are not reached and may still look like an empty object: the keys of a Hash, the members of a Set, and the values of a Hash that has a key of a class other than String, Symbol, Integer, Float, `true`, `false` and `nil`. To move a socket does not look through the VM: a server does that for each connection.

If a program with `MRB_NO_BOXING` moves often and has many objects, you can turn the check off. References in local variables still raise an exception.

```ruby
conf.gem(gemdir: "/path/to/picoruby-ractor/gems/picoruby-ractor") { |g| g.ractor moved: :fast }
```

- `Ractor.supports?(:checked_moves)` tells you which way your build was made.
- The configs in this repository for 32 bits and wasm use `MRB_WORD_BOXING`, where `:fast` makes no difference.

### To use less memory

On 64 bits you can also choose `MRB_WORD_BOXING`, which stores each value in 8 bytes instead of 16. Uses after a move then raise an exception at no cost. Write this before you add the gem.

```ruby
conf.cc.defines << "MRB_INT64" << "MRB_WORD_BOXING"
```

Under the same conditions, an array of integers took 30% less memory and Hashes took 19% less. In exchange, arithmetic with integers that do not fit in 63 bits took about 1.9 times as long, and programs with AOT took 20 to 32% longer.

## Add the other gems

Add a line for each gem that you use, in the same way as for `picoruby-ractor`. The build for PCs (`build_config/host.rb`) already has these four.

```ruby
here = "/path/to/picoruby-ractor"
conf.gem gemdir: "#{here}/gems/picoruby-ractor"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-sharing"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-active-object"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-pipeline"
```

| Gem | What your program requires |
|---|---|
| `picoruby-ractor-sharing` | `ractor-sharing` |
| `picoruby-ractor-active-object` | `ractor-active-object` |
| `picoruby-ractor-pipeline` | `ractor-pipeline` |
| `picoruby-ractor-socket` | `ractor-socket` |

[examples/03_sharing.rb](../examples/03_sharing.rb) shows how to use them.

## Sockets and web servers

To use sockets inside a Ractor you need a gem for it. It works on 64-bit Linux on a PC. We have not tried macOS.

`picoruby-socket` uses OpenSSL, so install its development files first: `libssl-dev` on Ubuntu, `openssl` from Homebrew on macOS. On macOS, the build finds the place where Homebrew keeps it. If yours is somewhere else, set `OPENSSL_DIR` to the directory that has its `include/` and `lib/`.

```sh
RACTOR_WEB=1 RACTOR_TARGET=web MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
build/web/bin/picoruby server.rb
```

In your own build config, this finds OpenSSL for the socket gem and links it. PicoRuby's socket gem itself is built as it is.

```ruby
here = "/path/to/picoruby-ractor"
require "#{here}/gems/picoruby-ractor-socket/build"
conf.gem core: 'picoruby-socket', &RACTOR_SOCKET
conf.gem gemdir: "#{here}/gems/picoruby-ractor"
conf.gem gemdir: "#{here}/gems/picoruby-ractor-socket"
```

If you use the web server picobrick, the one line for [picobrick-ractor](../examples/picobrick-ractor) sets up the sockets too.

## PicoRuby and mruby stay as they are

You add the gems to your build config, and that is all. No file, header or function of PicoRuby or mruby is patched, copied and changed, or replaced when linking. `test/untouched.rb` checks this for each build that the tests make.

## Use a gem with C code inside Ractors

A gem written in C works inside a Ractor only if it is registered as safe. A gem may be registered if its C code keeps nothing that belongs to a VM (classes, objects, `mrb_state` and so on) in `static` or global variables. Tables of constants are fine.

The gems that we checked in `bfe79ff` are registered from the start. They are listed in `safe_gems` in `gems/picoruby-ractor/mrbgem.rake`. For any other gem, check its source, and then write one of these.

- `def spec.ractor_safe? = true` in the `mrbgem.rake` of that gem
- `g.ractor gems: ["name-of-the-gem"]` in the build config. For example, with `gems: ["mruby-dir"]`, the `Dir` of PicoRuby `bfe79ff` worked from 4 Ractors at the same time

Gems written only in Ruby work without any of this.

## wasm

You need [Emscripten](https://emscripten.org/) (we checked version 7.0.0).

```sh
source /path/to/emsdk/emsdk_env.sh
MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/wasm.rb" rake
node ../picoruby-ractor/test/wasm.mjs build/picoruby-wasm-test/bin/picoruby.js ../picoruby-ractor/examples/01_first.rb
```

| | One thread (default) | With threads (`RACTOR_WASM_THREADS=16`) |
|---|---|---|
| Whether computations run at the same time | No. They take turns | Yes. fib(30) four times went from 755 to 252 ms |
| HTTP headers that the page needs | None | `Cross-Origin-Opener-Policy` and `Cross-Origin-Embedder-Policy` |
| While the main Ractor waits for another | The page keeps running | **The page stops** |
| Number of Ractors | 1,000 take 32 MB in total | As many as there are threads. The 17th hangs |

- Even with one thread you can run many jobs side by side without stopping the page. Try this one first.
- A Ractor cannot call JavaScript. Call it in the main Ractor, and send the results to other Ractors.
- Where signals from outside do not reach PicoRuby, the block of `trap(:INT)` does not run. This is the case for wasm in PicoRuby `bfe79ff`: pressing Ctrl+C in Node stops Node as a whole.
- If you do not use the runner that comes with PicoRuby, and run PicoRuby step by step from your own JavaScript (on Cloudflare Workers, for example), call `close` on each `Task` that has finished. Otherwise they stay, and the program gets slower and slower. This worked on the development server of Workers. We have not tried it in production.
- The name of the output directory is always `build/picoruby-wasm-test`. To make both kinds, use a separate PicoRuby tree for each.

## RP2350

Ractors share one VM, which runs on the second core. The build of R2P2 with this gem has a script: see [rp2350/README.md](../rp2350/README.md).

## ESP32-S3 (QEMU)

You can add this gem to R2P2-ESP32 and run it in QEMU. The steps are in [esp32/README.md](../esp32/README.md). We have not tried a real board.
