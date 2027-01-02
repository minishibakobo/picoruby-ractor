# Which one to use: Fiber, Task or Ractor

> **For** users of this gem (people who use Ractors in their own apps)

PicoRuby has three ways to do several things side by side. This page says which one fits what, and why. How Tasks and VMs work changes between versions, and the lines between the three move with it. Where exactly they are depends on your machine: [development.md](development.md#measuring) has the tasks that measure, and there is sample code in [examples/](../examples).

## By use

| Use | What fits | Why |
|---|---|---|
| Heavy computation that can be split, such as summing up a log | Ractor | Only Ractors compute at the same time |
| Asking others and waiting, with little to compute | Task or Fiber. A Ractor works too | While one waits, another runs. More cores have nothing to do here |
| The same, with heavy processing of the answers | Ractor | The processing is spread over the cores |
| Something that must stay on time while others compute, such as a job that runs every few milliseconds | Ractor for the computation | In one VM, a computation holds up the other Tasks |
| A web server or WebSockets with many connections | A Ractor for each connection | See [Building a server](#building-a-server) |
| Many chat rooms | A Ractor for each connection and each room | The rooms are spread over the cores |
| One chat room, with little to compute | Fiber or Task | Every message goes to everyone, and between Ractors each one is a copy |

There is also a class named `Thread`, but it is a Task inside. It does not make computation faster. Tasks and `Thread`s [cannot be created](cruby.md#what-does-not-work-inside-a-ractor) inside a Ractor.

## What they cost, and where the lines are

A Fiber costs least, a Task more and a Ractor most: to create it, to go to another one and back, and in memory while it waits. A Fiber is switched to inside one VM. A message to a Ractor is written out, read into another VM, and often has to wake a thread there.

- If you send items one by one to a Ractor that is already running, it pays off when an item takes longer than that message.
- If you call `Ractor.new` for each item, an item has to take longer still, for the Ractor has to be made too. It [can cost more from the main Ractor](#building-a-server).
- What you pass is copied, so passing many objects takes time. [Passing large data](design.md#passing-large-data) has the ways around it.

[examples/05_parallel_map.rb](../examples/05_parallel_map.rb) shows how to send lighter work in bundles.

## Together with AOT and GC

- **AOT (`conf.aot`) and Ractors add up.** One makes the computation itself faster, and the other spreads it.
- **A long computation compiled with AOT does not let other Tasks run in between.** Tasks in the same VM wait until it ends. Move the computation to a Ractor, and they do not.
- **Each VM has its own GC.** A job that creates many short-lived objects while many others stay alive gets faster just by moving it to one Ractor: the GC there does not have to go through those that stay.

## Building a server

For a web server, [picobrick-ractor](../examples/picobrick-ractor) is an example. Its server inherits from the one of picobrick and gives each connection a Ractor. In your app, only the name of the server changes.

If you write a server yourself, these properties of the gem matter.

- **Do not accept connections and call `Ractor.new` for each of them in the main Ractor.** The main VM looks at its sockets only every few milliseconds when it is idle. Each `Ractor.new` there also goes through the classes that the Ractors know, to see whether one has changed. Let a Ractor accept the connections and make the others.
- **Do not split receiving, processing and replying into separate Ractors.** Handing over costs time for each request, and one Ractor for each connection spreads the work over the cores just as well.
- When there is little to do, servers with Tasks or Fibers answer a few milliseconds late, because the main VM looks at its sockets about every 4 ms. A Ractor is woken at once.
- When each request needs heavy computation and the server is busy, connections that keep sending get ahead, and others may wait long.
