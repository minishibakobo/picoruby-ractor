# picobrick-ractor: a faster web server, with one word changed in your app

> **For** people who run a web server on PicoRuby, and for those who want to see in a working program what Ractors are good for

[picobrick](https://github.com/minishibakobo/picobrick) is a small web server written in PicoRuby. Add the mrbgem in this directory (`picoruby-picobrick-ractor`) to your build with one line and use `PicobrickRactor::Server` in place of `Picobrick::Server`: the same app then runs with one Ractor for each connection. Picobrick itself does not change.

| Requests per second, 32 connections kept open | picobrick alone | With this gem |
|---|---|---|
| Short response | 14,656 | **66,571** |
| Response built as JSON | 2,946 | **7,959** |

While two clients asked for heavy computation, the median time that others waited for a short response went from 28.6 ms to 0.05 ms. The [conditions and the other numbers](#measurements) are below.

## Add it

In your build config, add the line below the one for picobrick, and build again.

```ruby
conf.gem github: 'minishibakobo/picobrick', path: 'mrbgems/picobrick-bin', checksum_hash: 'e048f5dd9bdf3a4f8c8ebeedeb37f785e8b176f2'
conf.gem gemdir: "/path/to/picoruby-ractor/examples/picobrick-ractor"   # the line to add
```

Then change the name of the server in your app.

| Before | After |
|---|---|
| `Picobrick::Server.new(app: app)` | `PicobrickRactor::Server.new(app: app)` |
| `Rackup::Handler::Picobrick.run(app)` | `PicobrickRactor::Handler.run(app)` |
| `Rackup::Handler.pick("picobrick")` | `Rackup::Handler.pick("picobrick-ractor")` |

The old names keep working as picobrick alone. So does the `picobrick` command, which always uses its own server: for a Ractor for each connection, start your Rack app from a Ruby file like [rack.rb](rack.rb).

This one line also brings the gems for Ractors and sockets. The build needs the development files of OpenSSL (`libssl-dev` on Ubuntu).

We recommend `conf.picoruby(alloc_estalloc: false)` in place of a plain `conf.picoruby`. Without it, in PicoRuby `bfe79ff`, all Ractors compete for a single heap of a fixed size.

We checked 64-bit Linux with PicoRuby `bfe79ff` and picobrick `e048f5d` (0.2.0). If the files that this gem builds on are different in your picobrick, the build stops with an error, so that nothing breaks silently.

## Run the examples

Prepare as in [Try it](../../README.md#try-it) of this repository, and build in the PicoRuby directory.

```sh
RACTOR_WEB=1 RACTOR_TARGET=web MRUBY_CONFIG="$PWD/../picoruby-ractor/build_config/host.rb" rake all
cd ../picoruby-ractor/examples/picobrick-ractor
../../../picoruby/build/web/bin/picoruby app.rb 8080 &
../../../picoruby/build/web/bin/picoruby watch.rb 8080
kill %1
```

[app.rb](app.rb) is an ordinary picobrick app, with a `/` that answers at once and a `/primes` that counts prime numbers. [watch.rb](watch.rb) measures how long `/` takes to answer while two clients keep asking for `/primes`.

```
/        half of the answers within 0.3 ms, the slowest after 0.4 ms
```

Build with `RACTOR_WEB=tasks RACTOR_TARGET=web-tasks` to get picobrick without this gem. The same steps then gave half of the answers within 23 ms, and the slowest after 32 ms.

| File | What it is |
|---|---|
| [app.rb](app.rb) | An app for `Picobrick::Server` |
| [rack.rb](rack.rb) | A Rack app |
| [visits.rb](visits.rb) | All connections add to one counter |
| [watch.rb](watch.rb) | Measures the wait for a response next to heavy work |

## Apps that use outer variables

Ractors cannot share anything that may change later. If your app uses such a thing, the server prints one line with the reason when it starts, and runs with Tasks like picobrick alone. The responses are the same, but not faster.

```ruby
visits = 0
app = ->(request) { visits += 1; [200, {}, "#{visits}\n"] }
PicobrickRactor::Server.new(app: app).start
# picobrick: a Task for each connection, not a Ractor: cannot make a shareable Proc because the outer variable 'visits' may be reassigned.
```

To make it faster, rewrite the app like this.

| What the app uses | How to rewrite it |
|---|---|
| A string, array or Hash in an outer variable | If it never changes, make it a constant: `TABLE = Ractor.make_shareable(...)` |
| Something that the connections change together | `Ractor::TVar` or `Ractor::LockHash` (`picoruby-ractor-sharing`). See [visits.rb](visits.rb) |
| Instance variables such as `@name` (also at the top level) | Make them constants. If your app is an object with variables, freeze it with `Ractor.make_shareable(app)` before you pass it |
| `method(:name)` | `->(request) { name(request) }` |

## What does not work

With this gem, a route that meets one of these conditions answers with a 500. The reason goes to the standard error output. The server cannot tell this when it starts, so call every route once after you add the gem.

| Condition | Examples in PicoRuby `bfe79ff` | Use instead |
|---|---|---|
| Only the main Ractor can read it | `$name`, `ENV`, constants that are not frozen all the way down (`NAME = "bob"`, `USERS = { ... }`), instance variables of a class that hold such values | A constant made with `Ractor.make_shareable` |
| It calls a gem that does not work inside a Ractor | Regular expressions, `Dir` | `start_with?`, `split`, `include?` and so on. Some gems [can be added](../../docs/build.md#use-a-gem-with-c-code-inside-ractors) |
| It creates a Task inside a Ractor | `Task.new`, `Thread.new` | `Ractor.new` |
| A frozen app changes its own variables | `@count += 1` in `call` | `Ractor::TVar` |

Methods at the top level, your own classes, `JSON` and `File.read` work as they are.

## Measurements

December 31, 2026, on a Linux (x86_64) virtual machine with 4 cores and PicoRuby `bfe79ff`. The server had 3 cores and the client (wrk) had 1. Both columns use the same build settings and differ only in this gem. Each value is the median of 5 runs of 2 seconds, with the lowest and the highest in parentheses. The numbers change with the machine and the versions, so read them as rough sizes.

| Requests per second | picobrick alone | With this gem |
|---|---|---|
| Short response, 32 connections | 14,656 (13,885–15,314) | 66,571 (55,281–69,167) |
| Same, as a Rack app (`rack.rb`) | 10,912 (10,681–11,137) | 38,006 (33,807–43,559) |
| Response built as JSON, 32 connections | 2,946 (2,900–3,003) | 7,959 (6,775–9,071) |
| Short response, a new connection for each request, 16 clients | 340 (335–341) | 14,477 (14,165–15,515) |
| Short response, a single connection | 401 (369–468) | 15,665 (15,524–16,098) |
| Response built as JSON, a single connection | 311 (259–548) | 2,851 (2,757–2,920) |
| Response built as JSON, 32 connections, server on 1 core | 2,905 (2,860–2,980) | 2,838 (2,823–2,944) |
| All add to one counter (`TVar`), 32 connections | 12,872 (12,272–13,719) | 45,229 (42,028–54,398) |
| A table of 2,000 entries in an outer variable, a new connection for each request, 16 clients | 337 (337–339) | 2,575 (2,493–2,958) |
| Same, with the table in a constant | 338 (337–342) | 26,488 (19,975–30,642) |

| Wait for a short response next to clients that ask for heavy computation (ms) | picobrick alone | With this gem |
|---|---|---|
| 2 of them, median | 28.6 (28.5–28.6) | 0.05 (0.05–0.06) |
| 2 of them, slowest 1% | 37.1 (31.7–38.7) | 0.28 (0.24–0.31) |
| 8 of them, median | 98.2 (97.9–102) | 12.2 (12.2–12.2) |
| 8 of them, slowest 1% | 103 (102–110) | 12.4 (12.4–23.4) |

| Memory (PSS, MB) | picobrick alone | With this gem |
|---|---|---|
| Right after the start | 4.3 (4.3–4.34) | 5.02 (5.01–5.03) |
| With 500 waiting connections | 8.75 (8.75–8.78) | 10.2 (10.2–10.2) |

- **It is not faster on 1 core.** There are no other cores to share the heavy responses with.
- **A large table in an outer variable is copied for each connection.** In a constant it is not.
- **Once more clients ask for computation than there are cores, short responses wait their turn too.** Even then, the wait was about an eighth.
- picobrick alone is slow with a single connection because the main VM looks at its sockets about every 4 ms. It stops at about 340 new connections per second because it looks for them every 10 ms.

To measure again, use `rake speed:picobrick`.

## How it works

[mrblib/picobrick_ractor.rb](mrblib/picobrick_ractor.rb) has a class that inherits from `Picobrick::Server`, with a `start` of its own.

1. It turns the app into something that can go to other Ractors. If it cannot, it calls the `start` of picobrick
2. It creates one Ractor that listens, and passes it the socket with `move: true`
3. For each connection, that Ractor creates a new Ractor and passes it the connection. The `serve` of picobrick does the reading and writing

It also raises the number of connections that can wait to be accepted from 5 to 1,024, and when it starts, it freezes three constants of picobrick, for a Ractor can read only what is frozen.

## Limits

We checked these with PicoRuby `bfe79ff` and picobrick `e048f5d`.

| | picobrick alone | With this gem |
|---|---|---|
| More than 1,000 connections kept open | Drops new connections | Still answered with 1,500 |
| A connection that sends half a line and stops | A single one uses up a whole CPU core | Uses no CPU |
| `keep_alive_timeout` | Has no effect | Has no effect |
| Ctrl+C | Does not stop it | Does not stop it. Use `kill` |
| Connections kept open after `shutdown` | Closed with the next response | Go on until the client closes them or `max_keep_alive_requests` is reached |

A connection that has stopped is never closed. If your server is open to the public, close such connections after some time in a server that you put in front of it, or by similar means.
