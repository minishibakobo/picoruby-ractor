# RP2350 (Raspberry Pi Pico 2 W)

R2P2 runs on core 0, as it always does, with the USB, the radio and the UARTs. Core 1 runs one VM, in which all Ractors live (`vms: 1`). So one Ractor computes at the same time as the main one; several Ractors take turns on core 1. There is no operating system.

## Build

You need CRuby, CMake and the Arm GNU toolchain (`arm-none-eabi-gcc`), and a checkout of PicoRuby `bfe79ff` with its submodules. This gem changes nothing in it, except for `build/`.

```sh
ruby rp2350/firmware.rb ../picoruby
```

It prints the path of the UF2. With `PICORUBY_RACT=../picoruby-ract`, the firmware has `go { }` too.

PicoRuby's own `picoruby-socket` patches one file of lwIP there when it builds for these boards, and then `test/untouched.rb` of the tests for Linux says so. Put it back with this, or use a checkout of its own for the boards.

```sh
git -C ../picoruby/mrbgems/picoruby-r2p2/lib/pico-sdk/lib/lwip checkout src/apps/http/altcp_proxyconnect.c
```

## Writing to the flash

The program itself is in the flash, and while somebody writes there, nobody can read it. So core 1 has to stand still while core 0 writes a file, and while it reads the BOOTSEL button. Your program says when:

```ruby
Ractor.pause { File.open("/home/log.txt", "a") { |f| f.puts line } }
Ractor.pause { Machine.bootsel_pressed? }
```

**If you forget it, there is no exception.** Core 1 reads the flash at the wrong moment, and the board stops or goes on with wrong code. To raise an exception, this gem would have to put itself into the writing functions of PicoRuby, which it does not do. It is needed from the first `Ractor.new` on, also when no Ractor runs at that moment. The shell of R2P2 writes files too, so do not save with it while a program has Ractors.

To wait for a Ractor inside the block raises `Ractor::Error`, as it could not answer.

## Check

```sh
PICORUBY_RACT=../picoruby-ract ruby rp2350/firmware.rb ../picoruby check
ruby rp2350/board.rb FILE.uf2
```

The first command builds a firmware that has `check.rb` in place of the shell. The second one runs on macOS: it waits for a board that you connect while you hold BOOTSEL, copies the file to it and reads the result from the USB serial port. It ends with `RESULT PASS` or `RESULT FAIL`. The check writes to one sector of the flash, right after the firmware. `emulate.rb` runs the same firmware in [rp2350sim](https://github.com/akhenakh/rp2350sim).

## Things to watch out for

- To leave RAM for Ractors, the build leaves out the gems of PicoRuby for sound, MIDI, keyboards, Bluetooth, screens, HTTP and MQTT, and a few more. Sockets, WebSockets and dRuby stay, but not with `PICORUBY_RACT`: Ract takes much of the RAM, and with them `go { }` runs out of memory. The list is in `build_config.rb`; `RACTOR_LEAVE_OUT` is for a list of your own.
- The VM of the Ractors, its stack (16 KB) and the objects in it come from the same RAM as the main VM. They are taken when the first Ractor starts, and stay.
- RAM is short, and what goes over to the Ractors takes some of it. When code in a Ractor calls a method by a name that you have also defined at the top level, such as `run`, that method goes over too, with all that it uses. Ract calls `run`. Names of your own, or methods in a class, avoid that.
- What you give to a Ractor, as an argument or a message, is there three times for a moment: in the main VM, in the message and in the VM of the Ractors. The message is one piece of memory that doubles as it grows, so a large one needs a large free piece, and raises `NoMemoryError` where there is none, also with enough RAM free in all. Send large data in several messages.
- What a Ractor prints goes through core 0. If core 0 is busy in one C function for more than half a second, some of it can be lost. Lines of the main Ractor and of the others can change places, but what a Ractor printed before it sent a message comes before what the main one prints after it got that message.
- picoruby-psg uses core 1 too. A build config that has both stops with an error. If something else already runs on core 1, `Ractor.new` raises.
- `Machine.sleep` together with Ractors has not been tried.
- This is for the Arm cores of the RP2350, not for its RISC-V cores, and not for the RP2040.
