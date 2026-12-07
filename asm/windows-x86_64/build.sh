#!/usr/bin/env bash
# Build the Windows x86-64 port: NASM -> COFF object -> PE executable.
# Output: asm/windows-x86_64/build/ongoings-status.exe
#
# Needs nasm, lld-link and llvm-dlltool (any LLVM install). Works on Linux,
# macOS, or Windows under Git Bash / MSYS2. For a native Windows build
# without bash, see build.cmd.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build

# Make a kernel32 import library from ../kernel32.def.
llvm-dlltool -m i386:x86-64 -d ../kernel32.def -l build/kernel32.lib

# Assemble to a 64-bit COFF object.
nasm -f win64 -o build/statusline.obj statusline.asm

# Link: console program, entry point `start`, no C runtime, kernel32 only.
lld-link /nologo /machine:x64 /subsystem:console /entry:start /nodefaultlib \
    /out:build/ongoings-status.exe build/statusline.obj build/kernel32.lib

echo "built $(pwd)/build/ongoings-status.exe"
