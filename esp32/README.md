# Running on the ESP32-S3 in QEMU

> **For** users of this gem who want to try it on the ESP32-S3

These steps add `picoruby-ractor` to [R2P2-ESP32](https://github.com/picoruby/R2P2-ESP32) and run it in the QEMU of ESP-IDF. We checked them on Ubuntu 24.04 with the versions in the commands below. The numbers in the table of memory are of a slightly older version of this gem. We have not tried a real board.

GitHub and PyPI are enough. The steps also work where `components.espressif.com` and `dl.espressif.com` cannot be reached.

```sh
R=/path/to/picoruby-ractor
apt-get install -y libslirp0 libsdl2-2.0-0 ninja-build cmake python3-venv

# ESP-IDF and QEMU
git clone -b v5.5.4 --recursive --depth 1 --shallow-submodules https://github.com/espressif/esp-idf
export IDF_PATH=$PWD/esp-idf IDF_PYTHON_CHECK_CONSTRAINTS=no   # the constraints file is on dl.espressif.com
$IDF_PATH/install.sh esp32s3 && python3 $IDF_PATH/tools/idf_tools.py install qemu-xtensa
. $IDF_PATH/export.sh
pip install 'esptool>=4.9,<5'   # without the limit you get version 5, and the command that writes the eFuses fails

# R2P2-ESP32
git clone https://github.com/picoruby/R2P2-ESP32 && cd R2P2-ESP32 && git checkout bdb575a
git submodule update --init --recursive --depth 1
(cd components/picoruby-esp32/picoruby && git fetch --depth 1 origin bfe79ff14051f0820415361abd3821a69392cfed &&
  git checkout bfe79ff14051f0820415361abd3821a69392cfed && git submodule update --init --recursive --depth 1)
# If you can reach components.espressif.com, you do not need the next three lines
git clone --recursive --depth 1 -b v1.20.4 https://github.com/joltwallet/esp_littlefs components/littlefs
echo 'dependencies: {}' > main/idf_component.yml
export IDF_COMPONENT_MANAGER=0

CC=gcc AR=ar rake native:setup
bash scripts/qemu_boot_check.sh mruby   # runs R2P2-ESP32 with nothing added, until it prints `$> `

sed -i '$ i\  eval(File.read("#{ENV["PICORUBY_RACTOR"]}/esp32/gems.rb"), binding)' components/picoruby-esp32/build_config/xtensa-esp-picoruby.rb   # your build config: one line before its last "end"
export PICORUBY_RACTOR=$R RACTOR_TESTS=1 PICORB_TASK_STACK_SIZE=32768 HEAP_SIZE='(5*1024*1024)'
# export RACTOR_VMS=1   # the Ractors share one VM. Change the output directory (-B) too
rm -rf components/picoruby-esp32/picoruby/build/esp32-picoruby   # always delete this after changing an environment variable
idf.py -B build-ractor -D SDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfigs/qemu;sdkconfigs/spiram_quad" \
  -D SDKCONFIG=build-ractor/sdkconfig -D PICORB_VM=mruby set-target esp32s3
idf.py -B build-ractor build

export R2P2_BUILD=$PWD/build-ractor
ruby $R/test/qemu.rb $R2P2_BUILD $R/examples/01_first.rb

# From here on, for those who change this gem itself
QEMU_LIMIT=400 ruby $R/test/each.rb -t 400 $R/test/qemu.sh   # all tests, with a restart for each
COMPAT_LIMIT=60 ruby $R/compat/compare.rb $R/compat/probes.rb /path/to/ruby-4.1.0 $R/test/qemu.sh   # compares with CRuby, 60 seconds at most for each program
```

- `test/qemu.rb` starts the chip with your program as `/home/app.rb`, and waits for a mark at its end or for a crash. The first run is slow because it writes `/bin` and so on; later runs take about 2 seconds.
- `gems.rb` adds the gems to the build that the config describes. Without `RACTOR_TESTS`, it adds `picoruby-ractor` alone. In a build config of your own, one line does that: `conf.gem gemdir: "/path/to/picoruby-ractor/gems/picoruby-ractor"`.

## Before you put it on a chip

- **Handle SPI, I2C, UART, GPIO and the like in the main Ractor, and send only the results to other Ractors.** The gems for them are not registered as safe for Ractors (PicoRuby `bfe79ff`).
- Heavy computation that you move to a Ractor runs on another core than the main Ractor.
- How much memory you need depends a lot on the settings. We measured these values of the VM heap on 32-bit Linux.

| Setting | Needed at the start | One waiting Ractor |
|---|---|---|
| Default (a VM for each Ractor) | nothing | about 100 KB |
| `RACTOR_VMS=1` (all share one VM) | about 109 KB | about 1 to 1.5 KB |

In addition, each VM uses 16 KB for the stack of its thread.

## Things to watch out for

- **Give the main task a stack of 32 KB** (`PICORB_TASK_STACK_SIZE=32768`). With the default of 8 KB, larger programs corrupted the heap even without Ractors.
- After you change a setting with an environment variable, delete `components/picoruby-esp32/picoruby/build/esp32-picoruby` before you build again.
- If you enlarge the app partition in `partitions.csv`, the chip no longer starts. The place of the storage area is fixed inside picoruby-littlefs (PicoRuby `bfe79ff`).
- With `HEAP_SIZE` at 5 MB all tests pass, both with a VM for each Ractor and with `RACTOR_VMS=1`. `HEAP_SIZE` is for the VMs, and what they share takes the rest of the 8 MB: 4 MB and 6 MB were both too much for one of the two.
- With a VM for each Ractor, one that starts while the heap is full waits until another one has ended and given its memory back. It does not wait for Ractors that wait themselves (for a message, a time or a socket), and after 10 seconds in which none has ended it goes on in any case. If there is still not enough memory, its `value` raises a `Ractor::RemoteError` with a `NoMemoryError` as its cause. A Ractor that never ends and never waits therefore delays the start of others by up to 10 seconds when memory is short: let it `sleep_ms` in its loop.
- We have not tried a build with Wi-Fi, or a chip without PSRAM.
