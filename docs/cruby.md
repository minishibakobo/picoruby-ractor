# Differences from CRuby's Ractor

> **For** users of this gem (people who use Ractors in their own apps)

This gem is made so that you write the same code as for CRuby. How far that goes changes whenever this gem, PicoRuby or CRuby changes. This page is the result of comparing a slightly older version of this gem on PicoRuby `bfe79ff` with CRuby 4.1.0 (on Linux, with the default settings). To find out whether your code meets one of these differences, use the [lint](lint.md).

In this combination, the classes and methods are the same as CRuby's, apart from the added `Ractor.supports?`.

| What we compared | Same result |
|---|---|
| Small programs that check arguments, return values, exceptions and message passing one at a time | 173 to 174 of 207 (the result of one of them changes from run to run) |
| The Ractor tests that come with CRuby (`bootstraptest/test_ractor.rb`) | 133 of 216 (run the same way, CRuby itself passes 210) |

## Same code, different behavior

Most differences come from two properties of the design.

- **A Ractor runs in another VM than the main one, and what you pass is copied.** By default, two Ractors never point to the same object, and something that cannot be copied cannot be passed
- **When a Ractor uses a class, the class is found by reading the code, copied and frozen.** Later changes do not arrive, and methods that cannot be found from the code are not copied

These are the differences that we found in this version.

| Situation | CRuby | picoruby-ractor |
|---|---|---|
| Passing an object that is frozen or went through `make_shareable` | Both share the same object | The other side gets a copy with the same contents, and `equal?` is `false`. Long strings are still read in one place, and a large table is with [`Ractor::Table`](design.md#passing-large-data) |
| Passing an object of a subclass of `Range` | It arrives as the subclass | It arrives as a plain `Range` |
| Receiving with `value` | Passed without a copy | Copied. An `IO`, or a `Proc` not made with `Ractor.shareable_proc` or the like, cannot be returned (`Ractor::Error`). Singleton methods are dropped without an exception |
| Changing a class inside a Ractor that did not create it | `Ractor::IsolationError` | `FrozenError` |
| The main Ractor changes a class after a Ractor has started | The running Ractor sees it | The running Ractor does not see it |
| Calling a method that you added to a built-in class only through a name in a variable, as in `obj.send(name)` | Works | It may not be found, because the names in the code decide what is copied |
| Reading `ENV` inside a Ractor | Works | `Ractor::IsolationError`. Pass the values you need as arguments |
| Reading `STDOUT` or `STDERR` inside a Ractor | `Ractor::IsolationError` | Works |
| `uniq` on an array that has an element passed with `move: true` | `NoMethodError` in 4.1.0 (no exception in 3.3.6) | With few elements there is no exception, and the moved element stays in the result. Calling a method on it later raises `Ractor::MovedError`. With many elements (we checked 40), `uniq` raises `Ractor::MovedError` |
| Waiting for another Ractor with `join` or `value` in a block given to a method written in C, such as `Array.new(1) { }` | Waits | Waits if the other one is in another VM. In the same VM it could never go on, so it raises `Ractor::Error` |
| Calling `join` on itself | Hangs | Raises an exception |
| `require` inside a Ractor | Loads the file | Does nothing (`false`) for gems that are built in and files that the main Ractor loaded before it created the Ractor. For others, `LoadError` |
| `return` directly in the block of `Ractor.new` | `LocalJumpError` | The same by default. With a VM for each Ractor (`vms: 0`) there is no exception, and the Ractor ends with that value. Use `next`, which works in both |
| `# frozen_string_literal: true` | Has an effect | Has no effect (checked with PicoRuby `bfe79ff`). Add `.freeze` to string constants |

As in CRuby, something passed with `move: true` raises an exception when you use it through a reference that is left in an array or an instance variable. Calling a method on it raises `Ractor::MovedError`, and passing it to a method written in C raises `TypeError`. These cases do not raise.

- Code that only rearranges elements without looking at them, such as `[*list]`. CRuby is the same, and using the element that is left raises
- A String in an instance variable of a socket, such as the address that `remote_host` gives. It goes over with the socket as a copy, and whoever held it before can go on using it
- Code that splits a moved array into block parameters, such as `rows.each { |id, name| }`. CRuby 4.1.0 is the same: `name` becomes `nil`, and using `id` raises
- A build with [the setting that puts speed first](build.md#checking-for-uses-after-a-move). A reference that is left may be treated as an empty string or array

## What does not work inside a Ractor

Beyond the limits of CRuby's Ractors, anything that meets one of these conditions does not work. The examples are for a build with the config in this repository (`build_config/host.rb`).

| Condition | What happens when you use it | Examples |
|---|---|---|
| The C code remembers something of a VM in a `static` variable, which exists only once in the process | `Ractor::Error` | `picoruby-regexp` (`Regexp`; it keeps its class and cache for one VM only), `mruby-task` (`Task::Queue`, and `Mutex`, which uses it) |
| The gem is written in C and is not in the list of gems that Ractors may use | `Ractor::Error` or `NoMethodError` | `mruby-dir` (`Dir`), `mruby-eval` (`eval`). `Dir` does not meet the first condition, and works once you [add it](build.md#use-a-gem-with-c-code-inside-ractors). We have not tried adding `eval` |
| PicoRuby was built without it | `NoMethodError` and others | `Refinement`, `Rational` |

- A `Task` or a `Thread` cannot be created inside a Ractor. You get a `Ractor::Error`. Create a Ractor instead.
- Gems written only in Ruby work.
- In the main Ractor, all of these work as usual.

A program can ask with `Ractor.supports?`.

```ruby
Ractor.new { Ractor.supports?(:regexp) }.value   # => false
```
