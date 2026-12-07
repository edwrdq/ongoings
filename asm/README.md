# Assembly ports of the status line

Five hand-written assembly versions of `src/statusline.cpp` (`ongoings-status`).
They read the same input and print the same bytes as the C++ build.
`src/statusline.cpp` stays the reference.

| Target | Source | Toolchain | Talks to the OS through | Status |
|---|---|---|---|---|
| Linux x86-64 | `linux-x86_64/statusline.asm` | NASM + ld | raw syscalls | **tested** (native) |
| Linux ARM64 | `linux-arm64/statusline.s` | GNU as + ld (or clang + ld.lld) | raw syscalls | **tested** (qemu-user) |
| macOS ARM64 | `macos-arm64/statusline.s` | clang (Xcode CLT) | libSystem: `open`, `read`, `write`, `malloc`, `realloc`, `exit` | **untested** on a Mac; logic tested through a shim |
| Windows x86-64 | `windows-x86_64/statusline.asm` | NASM + lld-link | kernel32 only | **tested** (Wine) |
| Windows ARM64 | `windows-arm64/statusline.s` | clang + lld-link (or llvm-mingw) | kernel32 only | **untested** on Windows; logic tested through a shim |

None of them uses a C runtime. Sizes: 2–9 KB, except macOS (about 50 KB, mostly
page alignment and the code signature).

## Build

Every target has a `build.sh`. The output goes to `asm/<target>/build/`, which git ignores.

```bash
asm/linux-x86_64/build.sh     # needs nasm, ld
asm/linux-arm64/build.sh      # needs aarch64 binutils, or clang + ld.lld
asm/macos-arm64/build.sh      # on a Mac: clang. Elsewhere: clang + ld64.lld (link check)
asm/windows-x86_64/build.sh   # needs nasm, lld-link, llvm-dlltool
asm/windows-arm64/build.sh    # needs clang (or aarch64-w64-mingw32-clang), lld-link, llvm-dlltool
```

The Windows targets also have a `build.cmd` for building on Windows without bash.
They link against an import library that `llvm-dlltool` makes from `asm/kernel32.def`,
so neither a Windows SDK nor MinGW is needed.

To use one, point `statusLine.command` in `~/.claude/settings.json` at the binary,
the same way as for the C++ build.

## Test

```bash
tests/asm/run_tests.sh             # build everything, then test what can run here
tests/asm/run_tests.sh --no-build  # test the existing builds
```

The script builds the C++ reference with `g++ -O2` (or `clang++`) and generates 55 test cases into
`tests/asm/work/`. Each case is a transcript plus the stdin JSON that points to it.
For each port it can run, the script feeds in the same input and checks that stdout is byte-for-byte
identical to the reference (`cmp`) and that the exit code is 0.

The cases cover:
- choosing the marker: newest line, last marker in a line, falling back past bad markers, ignoring user lines;
- malformed and truncated markers, and the instruction's own `[ongoings N/M]` example;
- the bar: clamping, 0/N, N/N in green, an empty step;
- step text: where it ends (`"` or the two-character `\n` escape) and spaces;
- other escapes, UTF-8, CRLF, a missing final newline, an empty file, a directory as the path;
- stdin JSON quirks: spacing, `\/` escapes, an unterminated value, a missing key, a non-string value, the first key winning, a non-ASCII path;
- 32-bit overflow;
- a 20 MB transcript, a single 4.8 MB line, and a 1 MB step.

On this machine (Linux x86-64), the last run gave:

```
linux-x86_64:       55 passed, 0 failed    native
linux-arm64:        55 passed, 0 failed    qemu-aarch64-static
macos-arm64-shim:   55 passed, 0 failed    shim under qemu (see below)
windows-arm64-shim: 55 passed, 0 failed    shim under qemu (see below)
windows-x86_64:     55 passed, 0 failed    Wine 11.23
macos-arm64:        SKIPPED (needs an Apple Silicon Mac)
windows-arm64:      SKIPPED (needs Windows on ARM)
```

Wine runs use a private prefix in `tests/asm/.wineprefix` (git-ignored), never `~/.wine`.

### The shim (macOS and Windows ARM64 logic, off-device)

The two untested ports share their parsing code with the Linux ARM64 port. Only the OS layer differs.
`tests/asm/shim/` reassembles their unmodified source as Linux ARM64 programs.
Only section names and Mach-O's `@PAGE` syntax change.
It links them against stand-ins for libSystem and kernel32 that are built on Linux syscalls, then runs them under qemu.

The stand-ins check each call's arguments: `O_RDONLY`, `GENERIC_READ`, `OPEN_EXISTING`, sharing flags,
the measure-then-convert use of `MultiByteToWideChar`, and the heap handle.
They also check the calling convention:
- `sp` is 16-byte aligned at every call,
- `x18` is never touched (both macOS and Windows reserve it),
- every caller-saved register is overwritten with garbage after each call, so code that wrongly relies on one surviving breaks.

I checked that the shim catches real mistakes. Clobbering x18, misaligning the stack, and keeping a live value in x10
across a call each make it fail.

What the shim does **not** cover:
- the real Mach-O and PE loaders and import binding,
- real libSystem and kernel32 behaviour (pipes, sharing, errors),
- real UTF-8 → UTF-16 conversion.

The shim's version is a byte-per-unit copy. The real conversion is covered for Windows x64 under Wine by the non-ASCII path case.

## Testing the untested ports on real hardware

### macOS ARM64 (Apple Silicon)

```bash
xcode-select --install            # once, for clang
asm/macos-arm64/build.sh          # builds with clang -arch arm64 against the real libSystem
tests/asm/run_tests.sh --no-build # reference = clang++ build; runs the macos-arm64 port natively
```

On a Mac the script builds the reference with the system `g++`/`clang++` and runs the port natively.
The Linux and Windows builds are skipped because their toolchains are missing.
To try it in Claude Code, set `statusLine.command` to `asm/macos-arm64/build/ongoings-status`.

You can also copy the cross-linked binary from Linux (`asm/macos-arm64/build/ongoings-status`).
`ld64.lld` ad-hoc signs it, which Apple Silicon requires.
If macOS refuses to run it, re-sign it with `codesign -s - -f ongoings-status`, or build it on the Mac instead.

### Windows ARM64

The easiest route is WSL on the ARM machine. WSL runs the Linux reference natively and can launch Windows `.exe` files directly:

```bash
# inside WSL (Ubuntu) on the Windows on ARM machine
sudo apt install g++ clang lld llvm nasm
tests/asm/run_tests.sh
```

There, `uname -m` is `aarch64`, so the script:
- runs `windows-arm64/build/ongoings-status.exe` for real, passing it the transcript path as a Windows path from `wslpath -w`;
- runs the x64 `.exe` under Windows' x64 emulation;
- runs the Linux ARM64 port natively.

The same command in WSL on an x64 Windows machine tests Windows x64 natively too.

Without WSL, build with `asm\windows-arm64\build.cmd`, then try it by hand in PowerShell:

```powershell
'{"transcript_path":"C:\\Users\\you\\.claude\\projects\\...\\session.jsonl"}' |
    .\asm\windows-arm64\build\ongoings-status.exe
```

Compare that with the Linux reference's output for the same transcript, not with a Windows C++ build.
A MinGW or MSVC build of `statusline.cpp` writes stdout in text mode, so it ends the line with `\r\n`.
The ports always write `\n`, like the Linux build.

## Behaviour notes

The ports copy the C++ exactly, including its quirks:

- **`"transcript_path"` lookup:** the first occurrence of the key (with its quotes) is used, even if it is a value rather than a key. The value is the string after the next `:` and the next `"`.
- **Backslash escapes:** a backslash followed by any byte becomes that byte, so `\n` becomes `n` and `\/` becomes `/`.
- **The `"assistant"` filter:** a line counts only if it contains `"assistant"`, quotes included, anywhere in the line.
- **Numbers:** they wrap at 32 bits as g++ compiles them; signed overflow is undefined behaviour in C++, so this matches g++ at `-O2` specifically. For example, `[ongoings 4294967297/5]` reads as 1/5, and a total that wraps to zero or below is rejected. `filled = done * 20 / total` is computed in 32 bits too.
- **Exit code:** always 0. Nothing is printed when there's no marker, no file, or no key.

Where the Windows ports differ from a Windows C++ build, the ports match the Linux C++ build instead:

- **I/O mode:** they read and write raw bytes. There's no CRLF translation in either direction.
- **The path:** it is converted from UTF-8 and opened with `CreateFileW`, so non-ASCII paths work. A narrow-string `ifstream` would use the ANSI code page.
- **Sharing:** the transcript is opened with read, write and delete sharing, because Claude Code is appending to it while it's read.

## Layout

All five sources have the same structure, and they share the same labels where the syntax allows:

1. `read_all(stdin)` reads into a growing buffer: `mmap` + `mremap` on Linux, `malloc` + `realloc` on macOS, `HeapAlloc` + `HeapReAlloc` on Windows.
2. It finds the key, `:` and `"`, then unescapes the path in place. The write position always trails the read position.
3. It opens the transcript and runs `read_all` on it.
4. It walks the lines backwards. For lines containing `"assistant"`, it tries each `[ongoings ` from the right with `parse_marker`.
5. `print` builds the color, bar, reset and `N/M` in a small buffer, then writes the step straight from the transcript buffer.

The register map is at the top of each file, and every block has a comment.
