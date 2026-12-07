#!/usr/bin/env bash
# Build the Linux ARM64 port: GNU as syntax -> ELF object -> static executable.
# Output: asm/linux-arm64/build/ongoings-status
#
# Uses binutils (aarch64-linux-gnu-as / -ld) when present, which is the usual
# cross toolchain on Linux and is plain `as` / `ld` on an ARM64 Linux box.
# Otherwise falls back to clang's integrated assembler + ld.lld, which read
# the same GNU syntax.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build

if [ "$(uname -s)-$(uname -m)" = Linux-aarch64 ]; then
    AS=(as); LD=(ld)
elif command -v aarch64-linux-gnu-as >/dev/null && command -v aarch64-linux-gnu-ld >/dev/null; then
    AS=(aarch64-linux-gnu-as); LD=(aarch64-linux-gnu-ld)
elif command -v clang >/dev/null && command -v ld.lld >/dev/null; then
    AS=(clang --target=aarch64-linux-gnu -c -x assembler); LD=(ld.lld)
else
    echo "need aarch64-linux-gnu binutils, or clang + ld.lld" >&2; exit 1
fi

# Assemble to an AArch64 ELF object.
"${AS[@]}" -o build/statusline.o statusline.s

# Link with no libc and no start files: _start is our entry point.
"${LD[@]}" -static -nostdlib -s -e _start -o build/ongoings-status build/statusline.o

echo "built $(pwd)/build/ongoings-status"
