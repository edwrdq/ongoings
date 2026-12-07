#!/usr/bin/env bash
# Build the Linux x86-64 port: NASM -> ELF64 object -> static executable.
# Output: asm/linux-x86_64/build/ongoings-status
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build

# Assemble to a 64-bit ELF object.
nasm -f elf64 -o build/statusline.o statusline.asm

# Link with no libc and no start files: _start is our entry point.
# -s strips symbols.
ld -static -nostdlib -s -e _start -o build/ongoings-status build/statusline.o

echo "built $(pwd)/build/ongoings-status"
