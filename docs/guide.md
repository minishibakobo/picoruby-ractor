# Which one to use: Fiber, Task or Ractor

> **For** users of this gem (people who use Ractors in their own apps)

PicoRuby has three ways to do several things side by side. On this page we measured them with this gem and compared them. How Tasks and VMs work changes between versions, and the lines between the three move with it. The versions and conditions are in [Measurements](benchmarks.md), and there is sample code in [examples/](../examples).

## Results by use

In each row, small programs of the same shape ran on Linux with 4 cores. The best value is in bold.

| Use | One after another, or Fiber | Task | Ractor |
|---|---|---|---|
| Summing up a JSON log of 40,000 lines | 900 ms | 890 ms | **234 ms** |
| Asking something that takes 50 ms to answer 40 times, with heavy processing of the answers | 2,794 ms | 671 ms | **300 ms** |
| Same, with light processing | about 2,200 ms | 87 ms | **67 ms** |
| Three heavy computations in the background: how late a job that runs every 10 ms gets | 390 ms | 272 ms | **6.5 ms** |
| A web server that returns JSON, requests per second | — | 2,594 | **7,679** |
| 500 WebSocket connections, time to answer one message | 1.74 ms | 2.15 ms | **0.06 ms** |
| 20 chat rooms of 10 people, messages delivered per second | 248,377 | 156,515 | **459,497** |
| One chat room of 50 people, same | **298,092** | 278,830 | 252,625 |

There is also a class named `Thread`, but it is a Task inside. It does not make computation faster. Tasks and `Thread`s [cannot be created](cruby.md#what-does-not-work-inside-a-ractor) inside a Ractor.

## What they cost, and where the lines are

| | Fiber | Task | Ractor |
|---|---|---|---|
| Create it and let it finish | 0.6 µs | 4.4 µs | 36 µs |
| One round trip to another one | 0.14 µs | 1.5 µs | 27 µs |
| Memory for one that waits | 1.4 KB | 2.0 KB | 4.6 KB |

- If you send items one by one to a Ractor that is already running, it pays off when an item takes more than about 10 µs.
- If you call `Ractor.new` for each item, it pays off from about 30 µs. This holds when the block does only a small computation. It [can cost more from the main Ractor](#building-a-server).
- What you pass is copied. For 10,000 small Hashes this takes about 6 ms.

[examples/05_parallel_map.rb](../examples/05_parallel_map.rb) shows how to send lighter work in bundles.

## Together with AOT and GC

- **AOT (`conf.aot`) and Ractors add up.** Summing up the JSON log took about half the time with the AOT version of `picoruby-json` alone, and about a fifth with Ractors as well.
- **A long computation compiled with AOT does not let other Tasks run in between.** Tasks in the same VM waited up to about 200 ms. With the computation moved to a Ractor, they waited about 10 ms.
- **Each VM has its own GC.** A job that creates 600,000 short-lived strings while 1.5 million objects stay alive went from 251 ms to 142 ms just by moving it to one Ractor.

## Building a server

For a web server, [picobrick-ractor](../examples/picobrick-ractor) is an example. Its server inherits from the one of picobrick and gives each connection a Ractor. In your app, only the name of the server changes.

If you write a server yourself, these properties of the gem matter.

- **Do not call `Ractor.new` in the main Ractor for each connection.** The main Ractor examines the code that the block uses each time, so it does not get past about 300 connections per second. From inside a Ractor you get about 20,000.
- **Do not split receiving, processing and replying into separate Ractors.** Handing over adds 50 to 180 µs to each request, and at no amount of work was it faster than one Ractor for each connection (with JSON, 2,415 against 7,679 requests per second).
- When there is little to do, servers with Tasks or Fibers answer up to about 4 ms late, because the main VM looks at its sockets about every 4 ms. With Ractors it is about 0.1 ms.
- When each request needs heavy computation and the server is busy, connections that keep sending get ahead, and others may wait about 100 ms.
