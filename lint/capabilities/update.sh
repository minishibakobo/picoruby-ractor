#!/bin/sh
# update.sh PICORUBY [RUBY]: writes the lists of this directory again, from build_config/targets and from a CRuby 4.1.
# PICORUBY is its source tree. Nothing is compiled.
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
cd "$1"
while read -r file target config; do
  MRUBY_CONFIG="$root/build_config/targets/$config.rb" rake ractor:capabilities > /dev/null
  sed "s/\"target\": \"$target\"/\"target\": \"$file\"/" "build/$target/ractor_capabilities.json" > "$here/$file.json"
done <<LISTS
linux linux linux
linux-shared linux-shared linux_shared
wasm picoruby-wasm-test wasm
esp32 esp32 esp32
LISTS
[ -z "$2" ] || "$2" "$root/cruby/capabilities.rb" > "$here/cruby.json"
