# RP2350 (Raspberry Pi Pico 2 W)

R2P2 runs on core 0, as it always does, with the USB, the radio and the UARTs. Core 1 runs one VM, in which all Ractors live (`vms: 1`). So one Ractor computes at the same time as the main one; several Ractors take turns on core 1. There is no operating system.

## Build

You need CRuby, CMake and the Arm GNU toolchain (`arm-none-eabi-gcc`), and a checkout of PicoRuby `bfe79ff` with its submodules. Nothing in it is changed, except for `build/`.

```sh
ruby rp2350/firmware.rb ../picoruby
```

It prints the path of the UF2. With `PICORUBY_RACT=../picoruby-ract`, the firmware has `go { }` too.

## Check

```sh
PICORUBY_RACT=../picoruby-ract ruby rp2350/firmware.rb ../picoruby check
ruby rp2350/board.rb FILE.uf2
```

The first command builds a firmware that has `check.rb` in place of the shell. The second one runs on macOS: it waits for a board that you connect while you hold BOOTSEL, copies the file to it and reads the result from the USB serial port. It ends with `RESULT PASS` or `RESULT FAIL`. The check writes to one sector of the flash, right after the firmware. `emulate.rb` runs the same firmware in [rp2350sim](https://github.com/akhenakh/rp2350sim).

## Things to watch out for

- The VM of the Ractors, its stack (16 KB) and the objects in it come from the same RAM as the main VM. They are taken when the first Ractor starts, and stay.
- Core 1 stops while core 0 erases or writes the flash, as the program itself is in the flash.
- What a Ractor prints goes through core 0. If core 0 is busy in one C function for more than half a second, some of it can be lost.
- picoruby-psg uses core 1 too. Starting it after the first Ractor stops the board with a panic; after it has started, no Ractor can start.
- `Machine.sleep` together with Ractors has not been tried.
- This is for the Arm cores of the RP2350, not for its RISC-V cores, and not for the RP2040.
