# What the settings change

> **For** users of this gem (people who use Ractors in their own apps)

If you use the defaults, you do not need this page. Read it when you choose the number of VMs or the memory settings. It describes how the gem of this commit works, and values measured with PicoRuby `bfe79ff`. None of this is a promise to the outside, so it may change.

## The settings change how it works

For your Ractors, this gem sets up VMs (a VM is what runs the Ruby code) apart from that of the main Ractor. You can choose how the Ractors are spread over VMs, and how memory is divided.

| | `vms: 0` (a VM for each Ractor) | `vms: 1` or more (Ractors share VMs; the default on PCs, Linux and single-threaded wasm) |
|---|---|---|
| Number of VMs | One for each Ractor | A fixed number, which the Ractors share |
| Memory for one waiting Ractor (64 bits) | about 200 KB | about 5 KB |
| Create one and receive its value | about 560 µs | about 35 µs |
| Computations that run at the same time | As many as there are cores | As many as there are VMs |
| Whether a wait never stops the others, however you wait | It never does | [There are exceptions](#waits-that-stop-a-shared-vm) |

You write the same code for both, and on PCs both pass the same tests. The default is the right choice in most cases.

With `heap:`, each VM has a heap of its own. The memory allocator for microcontrollers (estalloc) has one lock for everything, so this helps when several Ractors create many strings or arrays. With the default settings on a PC there was hardly any difference.

Ractors in the same VM share the pauses of the GC and the limit on memory. Within one VM, a Ractor whose wait is over runs before one that keeps computing.

## Waits that stop a shared VM

These waits stop every Ractor in the same VM. If the one you wait for is in that VM too, neither can go on.

- Waiting inside a block that a C function calls. In PicoRuby `bfe79ff` these are, for example, `Hash.new { }`, `Array.new(n) { }` and `sort { }`. On single-threaded wasm you get a `Ractor::Error` instead of a stop. Elsewhere, `join` and `value` on a Ractor in the same VM also raise a `Ractor::Error`. `Ractor.receive` cannot know who will send, so it stays stopped
- A long wait inside a C function, for example while it reads from a serial port or looks up the IP address of a name

Ordinary blocks such as those of `each`, `map` and `loop` do not stop the VM. With `picoruby-ractor-socket`, sockets do not either.

## Sharing frozen contents

By default, frozen objects are also copied each time you pass them. If you build with `RACTOR_SHARE=1`, the contents of large frozen strings, Arrays and Hashes are kept in one place, and all Ractors read them there.

| | Copied (default) | Shared |
|---|---|---|
| Pass a table of 20,000 rows once | 53 ms | 0.03 ms (only the first time takes about 0.1 s) |
| Extra memory when 8 Ractors hold it | 73 MB | 0.05 MB |
| Small messages, computation | same | same |

There are conditions.

- It works on 64 bits only, and mruby itself needs a patch
- Anything below 1 KB, and Structs and Ranges, are copied instead of shared. There is no exception or warning

```sh
git -C mrbgems/picoruby-mruby/lib/mruby apply "$PWD/../picoruby-ractor/patches/mruby-shared-contents.patch"
RACTOR_SHARE=1 RACTOR_TARGET=share MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
```
