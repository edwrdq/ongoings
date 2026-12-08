# ongoings

Shows a progress bar under the Claude Code prompt for whatever Claude is working on:

```
██████████░░░░░░░░░░ 2/4 · Writing tests
```

No JavaScript: two small C++ programs, plus the status line hand-written(claude-written really) in assembly
for five platforms.

## Layout

```
install.sh             installer for Linux and macOS
src/statusline.cpp     status line command (the reference implementation)
src/inject.cpp         UserPromptSubmit hook that asks Claude to write markers
hooks/hooks.json       registers the hook when loaded as a plugin
asm/<target>/          assembly ports of the status line, each with build.sh
asm/README.md          per-target details: toolchains, test status, quirks
tests/asm/             byte-for-byte test suite for the ports (run_tests.sh)
```

## How it works

1. **`ongoings-inject`** is a `UserPromptSubmit` hook. On every prompt it adds an instruction for Claude:
   for a multi-step task, write a line like `[ongoings 2/4] Writing tests` at each step.
2. **`ongoings-status`** is a status line command. Claude Code gives it the transcript path on stdin.
   It finds the newest `[ongoings N/M]` marker Claude wrote and prints the bar
   (cyan while working, green when finished). It prints nothing when there's no marker.

## Install

On Linux or macOS:

```bash
curl -fsSL https://raw.githubusercontent.com/edwrdq/ongoings/main/install.sh | bash
```

or, from a clone, `./install.sh`. Then restart Claude Code.

You need a C++ compiler and python3. The installer builds both programs into
`~/.local/share/ongoings/bin` and adds the hook and the status line to `~/.claude/settings.json`.
It keeps your other settings and saves the previous file as `settings.json.ongoings-backup`.
It's safe to run again to update.

| Option | What it does |
|---|---|
| `--asm` | use the assembly status line instead of the C++ one |
| `--force` | replace a status line you already have (otherwise the installer stops) |
| `--uninstall` | remove the programs and their settings |

With `curl`, pass options like this: `... | bash -s -- --uninstall`.

### Manual install

This is the way on Windows, or to run ongoings as a plugin. Use this or the installer, not both,
or the hook runs twice. [Build](#build) first. The hook ships with the plugin. Load it with:

```bash
claude --plugin-dir /path/to/ongoings
```

Then point your status line at the second program in `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "/path/to/ongoings/bin/ongoings-status"
  }
}
```

## Build

```bash
cd ongoings
mkdir -p bin
g++ -O2 -std=c++17 -o bin/ongoings-status src/statusline.cpp
g++ -O2 -std=c++17 -o bin/ongoings-inject src/inject.cpp
```

### Assembly versions (optional)

Instead of the C++ `ongoings-status`, you can use a hand-written assembly build. None of them
needs a C runtime, and they're 2–9 KB.

| Platform | Build | Tested |
|---|---|---|
| Linux x86-64 | `asm/linux-x86_64/build.sh` (nasm, ld) | yes, natively |
| Linux ARM64 | `asm/linux-arm64/build.sh` (binutils, or clang + ld.lld) | yes, under qemu-user |
| macOS ARM64 | `asm/macos-arm64/build.sh` (clang) | not on a Mac yet; logic tested through a shim |
| Windows x86-64 | `asm/windows-x86_64/build.sh` or `build.cmd` (nasm, lld-link) | yes, under Wine |
| Windows ARM64 | `asm/windows-arm64/build.sh` or `build.cmd` (clang, lld-link) | not on Windows yet; logic tested through a shim |

Each build writes `asm/<target>/build/ongoings-status` (`.exe` on Windows). Point
`statusLine.command` at that file instead of `bin/ongoings-status`.

To check that every port prints exactly the same bytes as the C++ build:

```bash
tests/asm/run_tests.sh
```

It runs 55 test cases against every port that can run on the machine, and skips the rest.
[asm/README.md](asm/README.md) explains how to test the two untested ports on a Mac and on Windows on ARM.

## Notes

- The markers show up in Claude's replies. That's how the bar knows where it is.
- Claude follows the instruction most of the time, not always. If it skips a marker, the bar stays on the last one.
- The bar updates when Claude Code refreshes the status line, not the instant a marker is written.
- The instruction's own example (`[ongoings N/M]`) never matches, because the parser requires real digits
  and only reads Claude's messages.
