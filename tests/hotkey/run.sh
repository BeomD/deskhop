#!/bin/sh
# Builds and runs the host-side test for the output-switching hotkey.
#
# The hotkey matching rule has no Pico/TinyUSB runtime dependencies, and the
# modifier/key values come straight from src/include/user_config.h, so the test
# compiles with the host compiler and catches accidental shortcut regressions
# (e.g. going back to plain Ctrl + Tab) without flashing a board.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)

cc=${CC:-cc}
out=${1:-/tmp/dh_hotkey_test}

if ! $cc -std=c11 -O1 -g -Wall -Wextra \
    -DCFG_TUSB_MCU=OPT_MCU_RP2040 \
    -I "$root/src/include" \
    -I "$root/pico-sdk/lib/tinyusb/src" \
    "$here/test_hotkey.c" \
    -o "$out" 2>"$out.build.log"; then
    cat "$out.build.log" >&2
    exit 1
fi

rm -f "$out.build.log"
"$out"
