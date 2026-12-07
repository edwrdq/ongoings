#!/usr/bin/env bash
# Build the Windows ARM64 port: clang assembler -> ARM64 COFF -> PE executable.
# Output: asm/windows-arm64/build/ongoings-status.exe
#
# Uses llvm-mingw's aarch64-w64-mingw32-clang if it is installed, otherwise
# plain clang with --target=aarch64-pc-windows-msvc. Either way the link is
# done with lld-link against a kernel32 import library made from
# ../kernel32.def, so no Windows SDK is needed. Runs on Linux, macOS, or
# Windows under Git Bash / MSYS2 (see build.cmd for plain cmd.exe).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build

if command -v aarch64-w64-mingw32-clang >/dev/null; then
    CC=(aarch64-w64-mingw32-clang)
else
    CC=(clang --target=aarch64-pc-windows-msvc)
fi

# Make a kernel32 import library from ../kernel32.def.
llvm-dlltool -m arm64 -d ../kernel32.def -l build/kernel32.lib

# Assemble to an ARM64 COFF object.
"${CC[@]}" -c -o build/statusline.obj statusline.s

# Link: console program, entry point `start`, no C runtime, kernel32 only.
lld-link /nologo /machine:arm64 /subsystem:console /entry:start /nodefaultlib \
    /out:build/ongoings-status.exe build/statusline.obj build/kernel32.lib

echo "built $(pwd)/build/ongoings-status.exe"
