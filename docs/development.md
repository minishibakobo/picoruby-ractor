# Working on this gem

> **For** people who change this gem itself

How to test, measure and port the gem. The map of the code and the rules that must not be broken are in [index.html](index.html) (open it in a browser). This page describes the commit that it is in.

## Before you start

Put PicoRuby next to this repository (`../picoruby`), as in the [README](../README.md#try-it). If it is somewhere else, set the environment variable `PICORUBY`. To compare with CRuby, set `CRUBY` to a `ruby` of CRuby 4.1.

`rake` lists what you can run. The tasks are in three groups, by purpose.

| Name | Purpose |
|---|---|
| `quality:*` | Does it work correctly? |
| `speed:*` | Speed and memory. Stop other work while you measure |
| `load:*` | Does it hang or keep growing when it runs for a long time? |

Each setting has its own output directory (`RACTOR_TARGET`). `BUILDS` in the `Rakefile` says which name has which settings.

## What to run after a change

Most of the time, `rake quality:test` is enough. It builds only what changed.

| What you changed | Run this too |
|---|---|
| `src/guest.c`, sockets, the web server | `quality:settings`, `quality:tsan` |
| `safe_gems` in `mrbgem.rake` | `quality:lint` |
| Any C code | `quality:asan` |
| `src/table.c` | `quality:asan`, `quality:gc_stress`, `quality:tsan` |
| `src/guest.c`, where a Ractor ends | `quality:settings` (its `bits32` build) or, as [on a Mac](#on-a-mac), a build with `RACTOR_ALLOC=estalloc`: only there all VMs share a heap of a fixed size |
| `src/room.c` | `quality:settings` (its `bits32-own` build), and the tests in the [QEMU of the ESP32](../esp32/README.md) without `RACTOR_VMS`: it is there only where each Ractor has a VM of its own and all share a heap of a fixed size |
| `src/message.c`, `src/code.c`, and any C code that makes an object while it holds another new one | `quality:asan`, `quality:gc_stress` |
| Anything that concerns wasm | `quality:wasm` |
| Behavior that differs between platforms | `quality:lint` |
| Differences from CRuby | `quality:compat` |
| `examples/picobrick-ractor`, `upstream/` | `quality:settings` (its `web` build) |
| Public methods, `sig/`, code examples in the documents | `quality:types` (needs the gems rbs, rdoc and steep) |

The tests end with the number that passed, and the number that were skipped, with the reasons.

A test that cannot run on a platform skips itself with `skip "reason"`. A test that ends without checking anything counts as failed. The tests for sockets and the web server run only in the builds that have them (`web` and `tsan`). Other builds print one line that says so.

`quality:tsan` counts what ThreadSanitizer says in every test, also in those that pass, and fails when it is new. Known are the races of two functions that touch the tasks of a VM from another thread: `mrb_tick`, the timer of mruby-task, whose flags and queue the VM reads without a lock, and `host_signal` in `src/guest.c`, which sets the same flag in the same way to ask a computing VM to let others run.

`quality:asan` fails in the same way when a report is new. Known is one of PicoRuby's compiler (`bfe79ff`), in `compile.c` and `prism.c`: any `eval` of a String in a method or a block copies an empty name from or to NULL. It comes without this gem too. You can see it with `def w = eval("1")` and `w`.

`quality:gc_stress` finds objects that are not protected from the GC. It runs a full GC at every allocation. The `bits32` build of `quality:settings`, with its small heap, finds them faster if the GC happens to run in the right place, but it misses those that break only while memory grows. What `bits32` and `bits32-own` are for is the behavior when memory runs out, the second with a VM for each Ractor, as on the ESP32.

`quality:compat` runs the small programs of `compat/probes.rb` on CRuby and on this gem, and prints each one whose result differs. It is not a tool to check your own app. That is the [lint](lint.md).

To run the Ractor tests that come with CRuby, pass `bootstraptest/test_ractor.rb` from the CRuby source.

```sh
ruby compat/bootstraptest.rb /path/to/test_ractor.rb /path/to/ruby ../picoruby/build/ractor/bin/picoruby result.json
```

## Measuring

The documents have no numbers for speed and memory, as these change with the machine and the versions. Measure on the machine that you care about, with nothing else running. The tasks that compare with CRuby need `CRUBY`.

| What | Task |
|---|---|
| Creating, messages, memory and computation, next to CRuby | `speed:compare` |
| Whole programs, next to the same without Ractors | `speed:worth` |
| Fiber, Task and Ractor | `speed:which`. From what weight of a job on a Ractor pays off is `bench/worth/when.rb` |
| Servers | `speed:http` (needs wrk), `speed:websocket`, and for [picobrick-ractor](../examples/picobrick-ractor) `speed:picobrick` (needs wrk) |
| Passing a large table | `speed:share` |
| Two builds of this gem beside each other | `bench/beside.rb`, see below |
| Running for a long time | `load:ractors`, `load:server` (needs wrk) |
| wasm, with one thread and with more | `speed:wasm` |

To see whether a change made something slower, put the build from before it next to the one with it. `bench/beside.rb` runs them in turn, on Linux or a Mac, and prints speed and memory. This one needs wrk.

```sh
git worktree add ../before 2764279   # or another commit to compare with
cd ../picoruby
RACTOR_WEB=1 RACTOR_TARGET=before MRUBY_CONFIG="$PWD/../before/build_config/host.rb" rake all
RACTOR_WEB=1 RACTOR_TARGET=web MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
ruby ../picoruby-ractor/bench/beside.rb before=build/before/bin/picoruby now=build/web/bin/picoruby
```

## On a Mac

What Linux can not tell: the waits for sockets go by `poll`, the locks are those of macOS, and the linker and the sanitizers are those of Xcode. Run this on a Mac after a change of `ports/posix/hal.c`, of the sockets or of how things move.

```sh
xcode-select --install; brew install openssl wrk node emscripten
gem install rubocop rbs rdoc steep          # rbs 4 or later
export CRUBY=/path/to/ruby-4.1/bin/ruby
for t in test settings lint compat types wasm asan tsan gc_stress; do
  rake quality:$t > /tmp/$t.log 2>&1; echo "$t $?"
done
```

Read the log of each that does not end with 0. `bits32` and `bits32-own`, the last builds of `quality:settings`, do not exist on a Mac, as macOS has no 32-bit programs: an error there, after the six builds before them have passed, is expected. To have the allocator of the boards checked all the same, with shared VMs and with a VM for each Ractor:

```sh
cd ../picoruby
RACTOR_ALLOC=estalloc RACTOR_TARGET=estalloc MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
PICORUBY_HEAP_SIZE=65536 sh ../picoruby-ractor/test/run.sh build/estalloc/bin/picoruby
RACTOR_VMS=0 RACTOR_ALLOC=estalloc RACTOR_TARGET=estalloc-own MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
PICORUBY_HEAP_SIZE=65536 sh ../picoruby-ractor/test/run.sh build/estalloc-own/bin/picoruby
```

The heap of 6.4 MB that such a build has without `PICORUBY_HEAP_SIZE` (in KB) is too small for the program that runs the tests, with pointers of 64 bits.

Then measure as in the section before this one, with nothing else running and the power connected. Three things are to be looked at: `new` and `constant` are to be as fast as on `6ef2acf`, `trip` and `pair` are to be as fast as there, and with `RACTOR_ALLOC=estalloc` in both builds and `-c memory`, the new one is to take less time than `2764279`. For the last one, leave out `RACTOR_WEB=1`.

## The list of what works, and the lint

A build writes `build/NAME/ractor_capabilities.json`, a list of what Ractors can do with its settings. The lint, `Ractor.supports?` and the tests all use this list. You can make the list alone without a compiler.

```sh
cd ../picoruby
MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/targets/esp32.rb" rake ractor:capabilities
```

| Entry | Contents | Where it comes from |
|---|---|---|
| `behaviours` | Code whose result depends on the platform, and what happens | The table in `capabilities/behaviours.rb`. Each entry has a program that checks it |
| `raises`, `kernel_raises` | Methods that always raise inside a Ractor | Read from the source of the gems (`capabilities/scan.rb`) |
| `constants` | The classes in the build | Same |
| `features` | The answers of `Ractor.supports?` | The names of the gems |

When you change a behavior, change `behaviours.rb` too, and make the lists of the lint again with `sh lint/capabilities/update.sh ../picoruby /path/to/ruby-4.1`. When you add a report to the lint, add both code that it should report and correct code that it must not report to `lint/test/cases.rb`. `quality:lint` compares the answers of the lint with what really happens.

## Where descriptions and types go

Each thing is written in one place only. If two places disagree, what is in the right column finds it.

| What | Where | What finds a mismatch |
|---|---|---|
| How to use a method, its arguments, return value, exceptions and examples | RDoc comments in the Ruby source. For methods written in C, the `##` blocks in `gems/picoruby-ractor/mrblib/ractor.rb` | `test/documents.rb` runs the examples. `test/types.rb` finds what has no description |
| Types | `sig/`. For `Ractor` itself, only what is added, since rbs has CRuby's types | `test/signatures.rb` compares them with the methods and arguments of a built binary |
| The descriptions in `sig/` | Not written by hand. `ruby test/types.rb write` copies them from the source | `test/types.rb` |
| Differences between platforms | `capabilities/behaviours.rb` | `quality:lint` |
| Descriptions of the differences from CRuby | [Differences from CRuby](cruby.md) | `quality:compat` |

`active-object` and `pipeline` have no Ruby source here (see [the gems of others](#moving-to-another-version-of-the-gems-of-others)). Only their `mrbgem.rake`, `sig/` and `test/` are written here.

## Porting to another platform

A platform needs functions for locks, waiting, threads, the clock, memory and a timer. They are declared in `gems/picoruby-ractor/include/ractor_hal.h`, and `ports/posix/hal.c` (threads of an operating system), `ports/esp32/hal.c` (FreeRTOS) and `ports/rp2350/hal.c` (two cores and no operating system) are examples. The limit on the number of shared VMs (`vms:`) is the number of VMs that mruby-task can handle (`MRB_TASK_MAX_VMS`) minus the main one. With the defaults of `bfe79ff` that is 7.

## Moving to another version of PicoRuby

The tests find what changed. Nothing of PicoRuby is changed, but some of what the gem uses is not in mruby's public interface. The list, with the reasons, is in [The parts of mruby that are not public](#the-parts-of-mruby-that-are-not-public). Run `quality:test`, `quality:settings`, `quality:lint`, `quality:compat` and `quality:wasm`, and update every `bfe79ff` in the documents, together with the examples that depend on it. For the gems in `safe_gems`, check that their C code has no new `static` state.

For another version of picobrick, change the commit and the SHA-256 of the files in `examples/picobrick-ractor/mrbgem.rake`, and the commits in `build_config/`. If they do not match, the build stops.

## The parts of mruby that are not public

mruby marks its public functions with `MRB_API`. These are not among them. They are used as they are, never replaced, but a new version of mruby may change them.

| What | Why | Where |
|---|---|---|
| `GENERATED_TMP_mrb_*_gem_init` and `_final`, which the build of mruby writes | The VM of a Ractor has only the gems that are safe there. The public way starts all of them | `mrbgem.rake`, `src/vm.c` |
| The fields of `RString`, and the kind of String that reads the bytes of another one | The bytes of a long String go over without a copy | `src/message.c`, `src/table.c` |
| `mrb_gc_free_str`, `mrb_gc_free_hash`, `mrb_gc_free_iv`, `mrb_ary_decref`, the fields of `RBasic` | What was moved becomes a `Ractor::MovedObject` | `src/share.c` |
| `mrb_gc_each_live_object`, `mrb_obj_iv_set_force` | The references to it that are left, with `MRB_NO_BOXING` | `src/share.c` |
| `mrb_objspace_each_objects`, the field `frozen` of a class | The classes of a Ractor's VM are closed to changes | `src/vm.c`, `src/code.c` |
| `mrb_irep_incref`, the fields of `RProc` and `REnv`, `mrb_attr_reader`, `mrb_attr_writer` | A block or a method is put together in another VM | `src/code.c` |
| `mrb_const_missing`, `mrb_autoload_path`, `mrb_exc_backtrace`, `mrb_exc_raise_with_cause`, `mrb_presym_max` | Names and exceptions between VMs | `src/code.c`, `src/message.c`, `src/ractor.c` |
| `mrb_task_across_c_boundary`, `mrb_task_q_insert`, `mrb_task_q_delete`, `mrb_task_excl_enter`, `mrb_task_excl_exit`, the fields of `mrb->task` | Ractors that share a VM take turns | `src/guest.c`, `src/ractor.c` |
| `mrb_hal_task_init`, `mrb_hal_task_final` | The timer of each VM | `ports/posix/hal.c` |
| `mrb_task_excl_enter`, `mrb_task_enable_irq`, the fields of `mrb->task` and of the task that runs | The VM of the Ractors stays in its exclusion, and has a timer of its own on core 1 | `src/board.c` |

## Moving to another version of the gems of others

`upstream/upstream.rb` has the repository and the commit of each gem that `active-object` and `pipeline` build in. The build compiles the files as they are. They ask for each other with `require_relative`, so they run with an object of their own for `self`, which answers that (`upstream/upstream.c`).

1. Change the commit in `upstream/upstream.rb`, and in the table in [Building](build.md#the-gems-that-a-build-downloads).
2. See whether the gem has new files. The list of files, in the order in which they load, is in the `mrbgem.rake` of `active-object` or `pipeline`.
3. Update `sig/` if methods were added or changed, and run `quality:test` and `quality:types`.

## Known weaknesses

- A Ractor never leaves the VM that it started in, even if another VM is idle. If the heavy ones end up together, computations may not run at the same time.
- When each request needs heavy computation and there are many, clients that keep sending get ahead, and others wait long.
- `IO.select` inside a Ractor is that of mruby-io. While it waits, the other Ractors of its VM stand still.
- The main VM looks at its sockets about every 4 ms when it is idle (the picoruby-socket of PicoRuby `bfe79ff`).
- With `RACTOR_ALLOC=estalloc`, all VMs take their memory from one heap with one lock. Ractors that make many objects at once are much slower there than with the allocator of the C library. PicoRuby has no public way to give each VM a heap of its own. The default on PCs and Linux is the C library.
- There too, a VM that shares the heap collects all its garbage each time a Ractor ends that took a sixteenth of the heap or more (`MUCH_OF_HEAP` in `src/guest.c`). After a round of the GC it has to look through the whole heap to tell, so with much data that stays, the end of a Ractor takes longer.
- With a VM for each Ractor on a board, the room that one needs is a guess from the length of its message (`src/room.c`). Where the heap is hardly enough for a single one, a Ractor can still end with `NoMemoryError`, and one that never ends and never waits holds up the start of others for up to 10 seconds.
- With thousands of waiting connections, a server answers fewer requests per second than with fewer.
