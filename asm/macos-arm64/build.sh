#!/usr/bin/env bash
# Build the macOS ARM64 port.
# Output: asm/macos-arm64/build/ongoings-status
#
# On a Mac (needs the Xcode command line tools: xcode-select --install):
#   clang assembles the file and links it against libSystem, the normal
#   way, with _main as the entry point.
#
# Anywhere else, if clang and ld64.lld exist: it assembles the file and
# links it against a stub libSystem.tbd that lists only the six functions
# we use. That proves the file assembles and links as a Mach-O program.
# ld64.lld ad-hoc signs arm64 output, which Apple Silicon requires, so the
# result should run on a Mac too, but building on the Mac is the tested,
# recommended way.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build

if [ "$(uname -s)" = Darwin ]; then
    # Native: clang drives the assembler and Apple's linker. -arch arm64
    # also works on an Intel Mac (the result runs only on Apple Silicon).
    clang -arch arm64 -mmacosx-version-min=11.0 -o build/ongoings-status statusline.s
    echo "built $(pwd)/build/ongoings-status"
    exit 0
fi

command -v clang >/dev/null && command -v ld64.lld >/dev/null || {
    echo "not on a Mac and no clang + ld64.lld to cross-link with" >&2; exit 1; }

# Cross: assemble to a Mach-O arm64 object.
clang --target=arm64-apple-macos11 -c -o build/statusline.o statusline.s

# A stub of libSystem: just its install name, the symbols we call, and
# dyld_stub_binder, which the linker needs for lazy symbol binding.
cat > build/libSystem.tbd <<'TBD'
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-macos ]
install-name:    '/usr/lib/libSystem.B.dylib'
current-version: 1351
exports:
  - targets:     [ arm64-macos ]
    symbols:     [ _exit, _malloc, _open, _read, _realloc, _write, dyld_stub_binder ]
...
TBD

ld64.lld -arch arm64 -platform_version macos 11.0 11.0 -e _main \
    -o build/ongoings-status build/statusline.o build/libSystem.tbd
echo "built $(pwd)/build/ongoings-status (cross-linked; runs only on a Mac)"
