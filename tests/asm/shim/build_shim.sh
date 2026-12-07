#!/usr/bin/env bash
# Build the macOS ARM64 and Windows ARM64 ports as Linux ARM64 programs
# linked against the test shim, for run_tests.sh. Needs clang + ld.lld.
#   build_shim.sh OUTDIR
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="$1"; mkdir -p "$OUT"
CC=(clang --target=aarch64-linux-gnu)
CFLAGS=(-O1 -ffreestanding -fno-stack-protector -fno-builtin -nostdlib -fPIE)

# macOS source -> ELF: Mach-O section names and @PAGE/@PAGEOFF become ELF's.
sed -e 's/\\sym@PAGEOFF/:lo12:\\sym/' -e 's/\\sym@PAGE/\\sym/' \
    -e 's/^    \.section __TEXT,__const/    .section .rodata/' \
    -e 's/^    \.section __DATA,__data/    .data/' \
    "$ROOT/asm/macos-arm64/statusline.s" > "$OUT/macos-as-elf.s"
# Windows source -> ELF: only the read-only section name differs.
sed -e 's/^    \.section \.rdata,"dr"/    .section .rodata/' \
    "$ROOT/asm/windows-arm64/statusline.s" > "$OUT/windows-as-elf.s"

"${CC[@]}" "${CFLAGS[@]}" -c -o "$OUT/shim.o" "$HERE/shim.c"
"${CC[@]}" -c -x assembler-with-cpp -o "$OUT/stubs-mac.o" "$HERE/shim_stubs.s"
"${CC[@]}" -c -x assembler-with-cpp -DSHIM_WINDOWS -o "$OUT/stubs-win.o" "$HERE/shim_stubs.s"
"${CC[@]}" -c -o "$OUT/macos.o" "$OUT/macos-as-elf.s"
"${CC[@]}" -c -o "$OUT/windows.o" "$OUT/windows-as-elf.s"

ld.lld -static -e _start -o "$OUT/macos-arm64-shim" "$OUT/macos.o" "$OUT/stubs-mac.o" "$OUT/shim.o"
ld.lld -static -e _start -o "$OUT/windows-arm64-shim" "$OUT/windows.o" "$OUT/stubs-win.o" "$OUT/shim.o"
