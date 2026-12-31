#!/bin/sh
# qemu.sh PROGRAM [ARGS]: R2P2-ESP32 in QEMU as if it were a picoruby, for compat/ (with COMPAT_LIMIT=100).
# R2P2_BUILD is its build directory.
exec ruby "$(dirname "$0")/qemu.rb" "$R2P2_BUILD" "$@"
