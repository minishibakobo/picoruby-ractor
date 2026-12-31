# ESP32-S3のQEMUで動かす

> **対象**: このgemを使う人のうち、ESP32-S3への載せ方を試したい人

[R2P2-ESP32](https://github.com/picoruby/R2P2-ESP32)に`picoruby-ractor`を足し、ESP-IDFのQEMUで動かす手順です。Ubuntu 24.04で、下のコマンドにある版と、少し前のこのgemの組み合わせで確かめました。このコミットのgemでは動かし直していません。動きも数字もその組み合わせのものです。実機では試していません。

GitHubとPyPIだけで揃います。`components.espressif.com`と`dl.espressif.com`に届かない場所でも動きます。

```sh
R=/path/to/picoruby-ractor
apt-get install -y libslirp0 libsdl2-2.0-0 ninja-build cmake python3-venv

# ESP-IDFとQEMU
git clone -b v5.5.4 --recursive --depth 1 --shallow-submodules https://github.com/espressif/esp-idf
export IDF_PATH=$PWD/esp-idf IDF_PYTHON_CHECK_CONSTRAINTS=no   # 制約ファイルは dl.espressif.com にある
$IDF_PATH/install.sh esp32s3 && python3 $IDF_PATH/tools/idf_tools.py install qemu-xtensa
. $IDF_PATH/export.sh
pip install 'esptool>=4.9,<5'   # 制約なしだと5系が入り、eFuseを書くコマンドが通らない

# R2P2-ESP32
git clone https://github.com/picoruby/R2P2-ESP32 && cd R2P2-ESP32 && git checkout bdb575a
git submodule update --init --recursive --depth 1
(cd components/picoruby-esp32/picoruby && git fetch --depth 1 origin bfe79ff14051f0820415361abd3821a69392cfed &&
  git checkout bfe79ff14051f0820415361abd3821a69392cfed && git submodule update --init --recursive --depth 1)
git apply $R/esp32/R2P2-ESP32.patch
# components.espressif.com に届くなら、次の3行は要らない
git clone --recursive --depth 1 -b v1.20.4 https://github.com/joltwallet/esp_littlefs components/littlefs
echo 'dependencies: {}' > main/idf_component.yml
export IDF_COMPONENT_MANAGER=0

CC=gcc AR=ar rake native:setup
bash scripts/qemu_boot_check.sh mruby   # 何も足していない版が、`$> `を出すまで動く

export PICORUBY_RACTOR=$R RACTOR_TESTS=1 PICORB_TASK_STACK_SIZE=32768 HEAP_SIZE='(4*1024*1024)'
# export RACTOR_VMS=1   # Ractorが1つのVMに相乗りする設定。出力先（-B）も変える
rm -rf components/picoruby-esp32/picoruby/build/esp32-picoruby   # 環境変数を変えたら必ず消す
idf.py -B build-ractor -D SDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfigs/qemu;sdkconfigs/spiram_quad" \
  -D SDKCONFIG=build-ractor/sdkconfig -D PICORB_VM=mruby set-target esp32s3
idf.py -B build-ractor build

export R2P2_BUILD=$PWD/build-ractor
ruby $R/test/qemu.rb $R2P2_BUILD $R/examples/01_first.rb

# ここから先は、このgem自体を直す人向け
ruby $R/test/each.rb $R/test/qemu.sh   # テスト全件。1件ごとに起動し直す
COMPAT_LIMIT=60 ruby $R/compat/compare.rb $R/compat/probes.rb /path/to/ruby-4.1.0 $R/test/qemu.sh   # CRubyと比べる。1本60秒まで
```

- `test/qemu.rb`は、プログラムを`/home/app.rb`に入れて起動し、終わりの印かクラッシュを待ちます。最初の1回だけ`/bin`などを書くので遅く、2回目からは約2秒です。
- `R2P2-ESP32.patch`が足すのは、`build_config/xtensa-esp-picoruby.rb`のgemの指定だけです。`RACTOR_TESTS`がなければ`picoruby-ractor`だけが入ります。

## 載せる前に知っておくこと

- **SPI、I2C、UART、GPIOなどはメインで扱い、結果だけをRactorへ送ります。** これらのgemはRactorの中で使えるよう登録されていません（PicoRuby `bfe79ff`）。
- 重い計算は、Ractorへ移すとメインと別のコアで進みます。
- メモリは設定で大きく変わります。32ビットのLinuxで、VMのヒープを測った値です。

| 設定 | はじめに要る分 | 待っているRactor 1個 |
|---|---|---|
| 既定（Ractorごとに1つのVM） | なし | 約100 KB |
| `RACTOR_VMS=1`（1つのVMに相乗り） | 約109 KB | 約1〜1.5 KB |

このほかに、VM 1つにつきスレッドのスタックを16 KB使います。

## 気をつけること

- **メインのタスクのスタックは32 KBにします**（`PICORB_TASK_STACK_SIZE=32768`）。既定の8 KBでは、Ractorを使わない大きめのプログラムでもヒープが壊れました。
- 環境変数で設定を変えたら、`components/picoruby-esp32/picoruby/build/esp32-picoruby`を消してからビルドし直します。
- `partitions.csv`でアプリの区画を広げると、起動しなくなります。保存領域の場所がpicoruby-littlefsの中で固定されているためです（PicoRuby `bfe79ff`）。
- テストのうち、`File.foreach`を使う1件は通りません。既定（Ractorごとに1つのVM）では、大きな配列を多くのRactorに写す1件も、メモリが足りずに通りません。
- VMごとの専用ヒープ（`RACTOR_HEAP_BYTES`）、Wi-Fiを入れたビルド、PSRAMなしは試していません。
