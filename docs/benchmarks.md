# Measurements

> **For** users of this gem (people who use Ractors in their own apps)

These are the numbers behind [Which one to use](guide.md). If you only want the conclusions, read that page.

**Conditions**: December 29 and 30, 2026, on Linux (x86_64) virtual machines with 4 cores, with PicoRuby `bfe79ff` and CRuby 4.1.0 (without JIT). `picoruby-ractor` has its default settings, with 4 VMs (3 for the servers). Different tables may come from different machines, but each table comes from one. The values are medians of 3 to 5 runs. Memory is PSS (what a process really uses, with its part of the shared memory). The numbers change with the machine and the version of PicoRuby, so read them as rough sizes.

## Compared with CRuby

The memory of the whole process (MB), by the number of waiting Ractors.

| Number of Ractors | CRuby | picoruby-ractor |
|---|---|---|
| 0 | 13.0 | **2.7** |
| 100 | 16.5 | **3.8** |
| 1,000 | 53.5 | **7.9** |
| 10,000 | 424 | **44** |

The time that things take.

| | CRuby | picoruby-ractor |
|---|---|---|
| Create one and receive its value | 54 µs | **35 µs** |
| Send an integer from the main Ractor to another and get it back | 25 µs | 26 µs |
| Send a string of 100 KB | 49 µs | **33 µs** |
| Speed of computation without Ractors (how many times `fib(12)` runs per second) | **116,000** | 53,000 |

- picoruby-ractor uses less memory at every number of Ractors, and CRuby computes faster.
- We asked one Ractor for an answer while 8 others kept computing. With picoruby-ractor, the median was 0.01 to 0.03 ms. The slowest 1% took 0.03 ms on one machine and about 4 ms on another. CRuby with its default settings gave no answer within 60 seconds, and did with `RUBY_MAX_CPU=9`.

### Round trips between Ractors

The round trip in the table above is between the main Ractor and another one. When one or two pairs of Ractors send messages back and forth without a pause, a round trip is about 9 to 30 times as fast in CRuby. The time until two pairs finish everything differs by about 4 times. With 64 pairs at the same time, the difference was within the variation between runs.

These are round trips of one integer. In this table alone, the rows come from different machines, so compare only within a row. The lowest and highest of 5 runs are in parentheses.

| | CRuby | picoruby-ractor |
|---|---|---|
| One pair, time for a round trip | **0.92 µs** (0.90–0.93) | 28.1 µs (27.3–29.2) |
| Two pairs at the same time, time for a round trip | **3.4 µs** (2.1–3.8) | 30.6 µs (30.4–31.3) |
| 64 pairs at the same time, time for a round trip | 182 µs (157–187) | 143 µs (116–185) |
| Two pairs with 40,000 round trips each, until all are done | **320 ms** (255–371) | 1,320 ms (1,287–1,343) |

- In picoruby-ractor, two Ractors in different VMs wake each other's thread on every round trip. In the fourth row, about half of the CPU time went into the OS waking and switching threads.
- With a single VM (`vms: 1`), the fourth row took 206 ms. But then computations do not run at the same time.

## Compared with programs without Ractors

| Use | One after another | With Tasks | With processes | With Ractors |
|---|---|---|---|---|
| Summing up a JSON log of 40,000 lines | 900 ms, 4.6 MB | 890 ms | 370 ms, 12.2 MB | **234 ms, 5.8 MB** |
| Asking something that takes 50 ms to answer 40 times, and processing the answers | 2,794 ms | 671 ms | 376 ms, 71.2 MB | **300 ms, 6.6 MB** |
| Three heavy computations in the background: how late a job that should run every 10 ms gets | 390 ms | 272 ms | — | **6.5 ms** |
| Creating 600,000 short-lived strings (while 1.5 million other objects stay alive) | 251 ms, 112 MB | — | — | **142 ms, 103 MB** |
| Preparing 200 workers that share no objects | — | Not possible | 335 ms, 325 MB | **11 ms, 6.2 MB** |

How late the Task version gets depends a lot on how it is written. When it kept running without calling `sleep` while it was behind, it was 19 ms late.

With the AOT compiler of PicoRuby (`conf.aot`) added. These come from another machine than the table above.

| Use | One after another | One after another + AOT | Ractors | Ractors + AOT |
|---|---|---|---|---|
| Summing up a JSON log of 40,000 lines | 1,054 ms | 548 ms | 287 ms | **225 ms** |
| Asking something that takes 50 ms to answer 40 times, and processing the answers | 2,881 ms | 2,573 ms | 235 ms | **157 ms** |

CRuby, on the machine of the first table, sums up the same log in 88 ms one line after another, and in 39 ms with Ractors. This is because the code that reads JSON is written in Ruby in PicoRuby, and in C in CRuby.

## The cost of checking for uses after a move

We compared `moved: :checked` (the default), `moved: :fast` and `MRB_WORD_BOXING` with everything else the same: PicoRuby `bfe79ff` on 64-bit Linux with 4 cores, medians of 15 runs in turn (9 for the web server). [What the settings mean](build.md#checking-for-uses-after-a-move)

| Program | `:fast` | `:checked` | `MRB_WORD_BOXING` |
|---|---|---|---|
| Summing up a JSON log of 40,000 lines, one after another | 928 ms | 895 ms | 876 ms |
| Same, with 4 Ractors | 252 ms | 245 ms | 233 ms |
| `JSON.generate` | 53.5 ms | 55.0 ms | 53.3 ms |
| `JSON.parse` | 28.2 ms | 27.4 ms | 26.4 ms |
| Counting with a Hash | 64.6 ms | 69.6 ms | 73.7 ms |
| Sorting and summing an array of integers | 81.3 ms | 84.2 ms | 87.9 ms |
| Float | 38.6 ms | 39.0 ms | 40.0 ms |
| Integers that do not fit in 63 bits | 36.4 ms | 39.0 ms | 68.6 ms |
| A web server that returns JSON, requests per second | 7,915 | 7,780 | 7,885 |
| AOT: summing up the log, one after another | 456 ms | 490 ms | 566 ms |
| AOT: same, with 4 Ractors | 129 ms | 138 ms | 155 ms |
| AOT: `JSON.generate` | 19.3 ms | 21.6 ms | 25.5 ms |
| AOT: `JSON.parse` | 13.2 ms | 14.7 ms | 16.8 ms |

| Memory (PSS) | `:fast` | `:checked` | `MRB_WORD_BOXING` |
|---|---|---|---|
| Right after the start | 4.4 MB | 4.4 MB | 4.4 MB |
| 1,000 waiting Ractors | 9.2 MB | 9.2 MB | 8.4 MB |
| 400,000 integers in an array | 10.9 MB | 10.9 MB | 7.7 MB |
| 300,000 short strings | 21.9 MB | 21.9 MB | 19.4 MB |
| 60,000 Hashes with 4 elements | 26.9 MB | 26.9 MB | 21.8 MB |

## Fiber, Task and Ractor compared

| | Fiber | Task | Ractor |
|---|---|---|---|
| Create it and let it finish | 0.6 µs | 4.4 µs | 36 µs |
| One round trip to another one | 0.14 µs | 1.5 µs | 27 µs |
| Memory for one that waits | 1.4 KB | 2.0 KB | 4.6 KB |

How many times as fast 4 Ractors are as doing the jobs one after another, by the weight of a job.

| Time for one job | Sent one by one | Sent in bundles of 40 | `Ractor.new` for each job |
|---|---|---|---|
| 1 µs | 0.1 | 1.3–3.3 | 0.04 |
| 10 µs | 1.2–2.0 | 2.2–2.3 | 0.3–0.4 |
| 30 µs | 1.8–2.6 | 2.2–2.3 | 1.0–1.4 |
| 100 µs | 2.0–2.7 | 2.3–2.7 | 1.9–2.4 |

On the machine where we measured this table, even pure computation split into four got only 2.2 to 2.7 times as fast. Other machines, also with 4 cores, reached about 4 times.

## Servers

The server had 3 cores and the client had 1. This uses the `RACTOR_WEB=1` build.

### HTTP

Requests per second, with 32 connections kept open.

| Work for each request | All Tasks | A Ractor for each connection | Ractors for the work only (4) | Receiving, work and reply split |
|---|---|---|---|---|
| Light | 20,451 | **83,167** | 15,192 | 26,343 |
| 100 µs of computation | 6,476 | **20,199** | 18,451 | 8,040 |
| JSON (about 0.35 ms) | 2,594 | **7,679** | 5,439 | 2,415 |
| 1 ms of computation | 930 | **2,504** | 1,914 | 921 |
| 5 ms of computation | 195 | **593** | 384 | 185 |

Splitting by step adds 50 to 180 µs to each request. In addition, with the settings of this measurement (3 VMs), the Ractors that do the work end up in the same VM, so that their computations do not run at the same time. Even when we added idle Ractors to spread them out, it did not reach one Ractor for each connection (6,056 requests with JSON).

With a new connection for each request (16 connections), we got 21,148 requests with the listening socket in a Ractor too, 303 with only the listening socket in the main Ractor, and 5,560 with all Tasks.

### WebSocket

This includes the opening handshake of WebSocket, and reading and writing the frames. Each message has 40 bytes.

| | Task | Fiber | A Ractor for each connection | Ractors of CRuby |
|---|---|---|---|---|
| Back and forth without a pause, 50 connections (messages per second) | 63,903 | 92,157 | **232,095** | 179,567 |
| Same, with 1 ms of computation for each message | 952 | 952 | **2,865** | 2,310 |
| 500 connections, one message per second each, time to answer | 2.15 ms | 1.74 ms | **0.06 ms** | 0.09 ms |
| Same, memory | 8.3 MB | 7.9 MB | 10.0 MB | 64.4 MB |

When each message needs 1 ms of computation and the server is busy, the slowest 1% take 110 ms with Ractors, 54 ms with Fibers and 27 ms with the Ractors of CRuby.

### Chat rooms

What one member says goes to everyone in the room. The numbers are messages delivered per second.

| | Task | Fiber | A Ractor for each connection and each room | The same shape in CRuby |
|---|---|---|---|---|
| One room of 50 people | 278,830 | 298,092 | 252,625 | **302,930** |
| 20 rooms of 10 people | 156,515 | 248,377 | 459,497 | **516,688** |
| Same, with 100 µs of computation for each message | 55,900 | 63,850 | **178,432** | 145,572 |
| Memory with 20 rooms | 6.2 MB | 6.1 MB | 8.9 MB | 559 MB |

We did not measure members who come and go, or members who read slowly.

## Passing a large table

A frozen table of 20,000 rows, as a Hash and as a [`Ractor::Table`](design.md#sharing-frozen-contents). Measured on January 1, 2027, on a virtual machine (Linux, aarch64) with 4 cores. Compare only within this table.

| | Hash | `Ractor::Table` |
|---|---|---|
| Make it ready to pass | 5.9 ms | 8.2 ms |
| Pass it for the first time, and use it | 31 ms | 0.06 ms |
| Pass it again | 27 ms | 0.03 ms |
| Extra memory when 8 Ractors hold it | 93 MB | 0 MB |
| 300,000 look-ups in the main Ractor | 78–82 ms | 72 ms |
| The same in another Ractor | 72 ms | 68 ms |
| `each` over all rows | 4.8 ms | 4.8 ms |

`to_h` makes a Hash of all rows again, in 11 ms.

## Running for a long time

- With 200 Ractors waiting, we created and finished 3.35 million more in 20 minutes. There were no wrong answers, and memory went from 6.2 to 6.3 MB.
- The web server answered 21.46 million requests in 9 minutes. None failed, and memory went from 7.3 to 7.4 MB.

We have not run it for many hours.
