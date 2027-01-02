# What the settings change

> **For** users of this gem (people who use Ractors in their own apps)

If you use the defaults, you do not need this page. Read it when you choose the number of VMs, or pass large data. It describes how the gem of this commit works with PicoRuby `bfe79ff`. None of this is a promise to the outside, so it may change.

## The settings change how it works

For your Ractors, this gem sets up VMs (a VM is what runs the Ruby code) apart from that of the main Ractor. You can choose how the Ractors are spread over VMs.

| | `vms: 0` (a VM for each Ractor) | `vms: 1` or more (Ractors share VMs; the default on PCs, Linux and single-threaded wasm) |
|---|---|---|
| Number of VMs | One for each Ractor | A fixed number, which the Ractors share |
| Memory for one waiting Ractor | A whole VM, and the stack of a thread | A task of the VM: a small part of that |
| Creating one | Opens a VM and starts a thread | Makes a task in a VM that is there |
| Computations that run at the same time | As many as there are cores | As many as there are VMs |
| Whether a wait never stops the others, however you wait | It never does | [There are exceptions](#waits-that-stop-a-shared-vm) |

You write the same code for both, and on PCs both pass the same tests. The default is the right choice in most cases.

Ractors in the same VM share the pauses of the GC and the limit on memory. Where all VMs take their memory from one heap of a fixed size, as on boards, a Ractor that took much of it is cleared away before `value` returns or others hear of its end. Within one VM, a Ractor whose wait is over runs before one that keeps computing.

## Waits that stop a shared VM

These waits stop every Ractor in the same VM. If the one you wait for is in that VM too, neither can go on.

- Waiting inside a block that a C function calls. In PicoRuby `bfe79ff` these are, for example, `Hash.new { }`, `Array.new(n) { }` and `sort { }`. On single-threaded wasm you get a `Ractor::Error` instead of a stop. Elsewhere, `join` and `value` raise a `Ractor::Error` too when the Ractor is in the same VM, or in a VM that is stopped by such a wait for a Ractor of this one. Two cases stay stopped without an error: `Ractor.receive`, which cannot know who will send, and a wait for a Ractor that itself waits, outside of any C function, for one in this VM
- A long wait inside a C function, for example while it reads from a serial port or looks up the IP address of a name

Ordinary blocks such as those of `each`, `map` and `loop` do not stop the VM. With `picoruby-ractor-socket`, sockets do not either, except in `IO.select`: use `wait_readable` of the socket, which takes a time limit.

## Passing large data

A frozen object is also copied each time you pass it. There are three ways around that.

| What | How |
|---|---|
| A long String that you do not need any more | `send(text, move: true)`: its bytes change owner |
| A frozen String of 1 KB or more | Nothing to do: all Ractors read its bytes in one place |
| A large Hash or Array that several Ractors read | `Ractor::Table` |

```ruby
PRICES = Ractor::Table.new({ "apple" => { "yen" => 120, "tags" => ["red"] } })
Ractor.new { PRICES["apple"]["yen"] }.value   # => 120
```

A `Ractor::Table` is not a Hash. It never changes, and what you ask it for becomes an object at that moment. A Hash or an Array inside is a `Ractor::Table` again; `to_h` and `to_a` make ordinary ones. It can hold Hashes, Arrays, Strings, Symbols, Integers, Floats, `true`, `false` and `nil`. Anything else raises a `Ractor::Error` when you make the table. CRuby does not have this class: there, `Ractor.make_shareable` is enough.

A large constant of a class is copied once for each VM, when a Ractor there first reads it. A Ractor that never reads it takes no memory for it.
