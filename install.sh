#!/usr/bin/env bash
# ongoings installer for Linux and macOS.
#
#   ./install.sh               build, install, and register with Claude Code
#   ./install.sh --uninstall   undo all of that
#   ./install.sh --help        all options
#
# Also works without a clone:
#   curl -fsSL https://raw.githubusercontent.com/edwrdq/ongoings/main/install.sh | bash

set -euo pipefail

TARBALL=https://github.com/edwrdq/ongoings/archive/refs/heads/main.tar.gz
TMP=

usage() {
    cat <<'USAGE'
Usage: install.sh [options]

  --asm         use the assembly status line for this platform instead of C++
  --force       replace a status line you already have configured
  --uninstall   remove the programs and their Claude Code settings
  -h, --help    show this help

Environment:
  ONGOINGS_HOME       install location (default: ~/.local/share/ongoings)
  CLAUDE_CONFIG_DIR   Claude Code config directory (default: ~/.claude)
  CXX                 C++ compiler (default: the first of g++, clang++, c++)
USAGE
}

die() { printf 'ongoings: %s\n' "$*" >&2; exit 1; }
say() { printf 'ongoings: %s\n' "$*"; }

# settings <check|install|uninstall>: inspect or edit settings.json.
# Other settings are kept. The previous file is saved as settings.json.ongoings-backup.
settings() {
    python3 - "$1" "$SETTINGS" "$BIN" "$FORCE" <<'PY'
import json, os, shlex, shutil, sys, tempfile

action, path, bindir, force = sys.argv[1:]
path = os.path.realpath(path)  # write through a symlink (dotfiles), don't replace it
status_cmd = shlex.quote(os.path.join(bindir, "ongoings-status"))
inject_cmd = shlex.quote(os.path.join(bindir, "ongoings-inject"))

def fail(msg):
    sys.exit("ongoings: " + msg)

data, existed = {}, os.path.exists(path)
if existed:
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
        data = json.loads(text) if text.strip() else {}
    except (OSError, ValueError) as e:
        fail(f"can't read {path}: {e}")
if not isinstance(data, dict):
    fail(f"{path} is not a JSON object")
before = json.dumps(data)

hooks = data.get("hooks", {})
groups = hooks.get("UserPromptSubmit", []) if isinstance(hooks, dict) else None
if not isinstance(groups, list):
    fail(f'unexpected "hooks" format in {path}')

line = data.get("statusLine")
ours = isinstance(line, dict) and line.get("command") == status_cmd

if action != "uninstall" and line and not ours and force != "1":
    fail(f"{path} already has a status line:\n  {json.dumps(line)}\n"
         "Nothing was changed. Run again with --force to replace it.")
if action == "check":
    sys.exit()

# Drop our hook wherever it is, so reinstalling never duplicates it.
kept = []
for g in groups:
    if isinstance(g, dict) and isinstance(g.get("hooks"), list):
        rest = [h for h in g["hooks"]
                if not (isinstance(h, dict) and h.get("command") == inject_cmd)]
        if len(rest) != len(g["hooks"]):
            if not rest:
                continue
            g = {**g, "hooks": rest}
    kept.append(g)

if action == "install":
    kept.append({"hooks": [{"type": "command", "command": inject_cmd}]})
    if not ours:
        data["statusLine"] = {"type": "command", "command": status_cmd}
elif ours:
    del data["statusLine"]

if kept:
    hooks["UserPromptSubmit"] = kept
    data["hooks"] = hooks
elif groups:
    del hooks["UserPromptSubmit"]
    if not hooks:
        del data["hooks"]

if json.dumps(data) == before:
    sys.exit()

os.makedirs(os.path.dirname(path), exist_ok=True)
if existed:
    shutil.copy2(path, path + ".ongoings-backup")
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".settings-")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    if existed:
        shutil.copymode(path, tmp)
    os.replace(tmp, path)
except BaseException:
    if os.path.exists(tmp):
        os.unlink(tmp)
    raise
PY
}

find_source() {
    local self=${BASH_SOURCE[0]:-}
    if [ -n "$self" ] && [ -f "$self" ]; then
        SRC=$(cd "$(dirname "$self")" && pwd)
        [ -f "$SRC/src/statusline.cpp" ] && return
    fi
    # Running from a pipe or as a lone file: fetch the source.
    command -v curl >/dev/null || die "curl is needed to download the source"
    say "downloading the source"
    curl -fsSL "$TARBALL" -o "$TMP/src.tar.gz" || die "download failed: $TARBALL"
    mkdir "$TMP/src"
    tar -xzf "$TMP/src.tar.gz" -C "$TMP/src" --strip-components=1
    SRC=$TMP/src
}

find_cxx() {
    local c
    for c in ${CXX:+"$CXX"} g++ clang++ c++; do
        if command -v "$c" >/dev/null; then COMPILER=$c; return; fi
    done
    die "no C++ compiler found. Install g++ or clang++ (macOS: xcode-select --install)"
}

build() {
    find_cxx
    say "building with $COMPILER"
    "$COMPILER" -O2 -std=c++17 -o "$TMP/ongoings-inject" "$SRC/src/inject.cpp"
    if [ "$ASM" = 0 ]; then
        "$COMPILER" -O2 -std=c++17 -o "$TMP/ongoings-status" "$SRC/src/statusline.cpp"
        return
    fi
    local target
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64)               target=linux-x86_64 ;;
        Linux-aarch64|Linux-arm64)  target=linux-arm64 ;;
        Darwin-arm64)               target=macos-arm64 ;;
        *) die "no assembly version for $(uname -s) $(uname -m); run without --asm" ;;
    esac
    say "building the $target assembly status line"
    bash "$SRC/asm/$target/build.sh"
    cp "$SRC/asm/$target/build/ongoings-status" "$TMP/ongoings-status"
}

main() {
    ASM=0 FORCE=0
    local uninstall=0
    while [ $# -gt 0 ]; do
        case $1 in
            --asm)       ASM=1 ;;
            --force)     FORCE=1 ;;
            --uninstall) uninstall=1 ;;
            -h|--help)   usage; exit 0 ;;
            *)           usage >&2; die "unknown option: $1" ;;
        esac
        shift
    done

    case $(uname -s) in
        Linux|Darwin) ;;
        *) die "this installer supports Linux and macOS; see README.md for Windows" ;;
    esac

    local home=${ONGOINGS_HOME:-$HOME/.local/share/ongoings}
    case $home in /*) ;; *) home=$PWD/$home ;; esac
    BIN=$home/bin
    SETTINGS=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json
    command -v python3 >/dev/null || die "python3 is needed to edit settings.json"

    if [ "$uninstall" = 1 ]; then
        settings uninstall
        rm -f "$BIN/ongoings-status" "$BIN/ongoings-inject"
        rmdir "$BIN" "$home" 2>/dev/null || true
        say "uninstalled"
        return
    fi

    settings check  # stop early, before building or changing anything
    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT
    find_source
    build
    mkdir -p "$BIN"
    # Copy next to the target, then rename: safe even while the old one is running.
    local p
    for p in ongoings-status ongoings-inject; do
        cp "$TMP/$p" "$BIN/.$p.new"
        chmod 755 "$BIN/.$p.new"
        mv -f "$BIN/.$p.new" "$BIN/$p"
    done
    settings install
    say "installed to $BIN"
    say "registered in $SETTINGS"
    say "restart Claude Code to see the progress bar"
}

main "$@"
