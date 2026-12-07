#!/usr/bin/env bash
# =============================================================================
# Byte-for-byte tests for the assembly ports of src/statusline.cpp.
#
#   tests/asm/run_tests.sh            build everything, test what can run here
#   tests/asm/run_tests.sh --no-build test existing builds only
#
# How it works:
#   1. Build the C++ reference (g++ or clang++) and every port whose
#      toolchain is present (each asm/<target>/build.sh).
#   2. Generate the test cases: transcripts plus the stdin JSON to feed in.
#   3. For each port that can run on this machine (natively, under
#      qemu-user, under Wine, or from WSL on a Windows host), feed it the
#      same input as the reference and compare stdout with cmp. Exit code
#      must be 0 as well. The macOS and Windows ARM64 sources also run on
#      Linux through a checked stand-in for libSystem/kernel32 (shim/).
#
# The stdin of most cases is a template with @PATH@ in it. It is filled in
# per target with that target's spelling of the transcript path (a Windows
# path for Wine), JSON-escaped. The output never contains the path, so every
# target must print exactly what the reference prints for the Linux path.
#
# Written for bash 3.2 too, so it also runs on macOS.
# =============================================================================
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$ROOT/tests/asm/work"         # generated cases and outputs (gitignored)
DO_BUILD=1
[ "${1:-}" = "--no-build" ] && DO_BUILD=0

rm -rf "$WORK"
mkdir -p "$WORK/cases" "$WORK/bin"

# -----------------------------------------------------------------------------
# 1. Builds
# -----------------------------------------------------------------------------
echo "== building reference"
CXX="${CXX:-}"
if [ -z "$CXX" ]; then
    if command -v g++ >/dev/null; then CXX=g++; else CXX=clang++; fi
fi
"$CXX" -O2 -std=c++17 -o "$WORK/bin/reference" "$ROOT/src/statusline.cpp" || exit 1

TARGETS="linux-x86_64 linux-arm64 macos-arm64 windows-x86_64 windows-arm64"
if [ $DO_BUILD = 1 ]; then
    for t in $TARGETS; do
        echo "== building $t"
        if ! "$ROOT/asm/$t/build.sh"; then
            echo "   (build failed or toolchain missing; $t will be skipped)"
        fi
    done
fi

# -----------------------------------------------------------------------------
# 2. Test cases
#    Each case is a directory with:
#      transcript.jsonl  the transcript file
#      stdin             either a template with @PATH@, or (stdin.raw) used
#                        exactly as is
# -----------------------------------------------------------------------------
DEFAULT_STDIN='{"session_id":"abc","transcript_path":"@PATH@","cwd":"/x"}'

# new_case NAME [stdin-template]: start a case; transcript lines come on stdin.
new_case() {
    mkdir -p "$WORK/cases/$1"
    cat > "$WORK/cases/$1/transcript.jsonl"
    printf '%s' "${2:-$DEFAULT_STDIN}" > "$WORK/cases/$1/stdin"
}
# raw_case NAME: stdin given exactly (no path substitution) on stdin.
raw_case() {
    mkdir -p "$WORK/cases/$1"
    : > "$WORK/cases/$1/transcript.jsonl"
    cat > "$WORK/cases/$1/stdin.raw"
}
# A typical assistant line carrying text T (T is raw JSON string content).
A() { printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$1"; }
U() { printf '{"type":"user","message":{"content":"%s"}}\n' "$1"; }

# --- basics -------------------------------------------------------------------
{ U 'hi'; A 'Sure.'; } | new_case no_marker
A '[ongoings 2/4] Writing tests' | new_case simple
A '[ongoings 4/4] Done' | new_case finished_green
A '[ongoings 7/4] Over' | new_case clamp_done_to_total
A '[ongoings 0/5] Starting' | new_case zero_done
A '[ongoings 1/1]' | new_case one_of_one_no_step
A '[ongoings 1/3] Step one\n\nmore text' | new_case step_ends_at_escaped_newline
A '[ongoings 2/3]     lots of spaces   ' | new_case spaces_skipped_trailing_kept
A '[ongoings 2/3]no space' | new_case no_space_after_bracket
A '[ongoings 007/010] leading zeros' | new_case leading_zeros
A '[ongoings 2/5] Écriture des tests ✓ 日本語' | new_case utf8_step
A '[ongoings 1/2] tab\there \"quoted\" back\\slash' | new_case other_escapes_in_step

# --- choosing which marker -----------------------------------------------------
{ A '[ongoings 1/3] first'; U 'ok'; A '[ongoings 2/3] second'; } | new_case newest_line_wins
A '[ongoings 1/3] a\n[ongoings 2/3] b\n[ongoings 3/3] c' | new_case last_in_line_wins
{ A '[ongoings 1/3] older'; A '[ongoings 2/3] good then [ongoings N/M] example'; } | new_case bad_last_falls_back_in_line
{ A '[ongoings 1/3] older'; A 'only [ongoings N/M] here'; } | new_case bad_line_falls_back_to_older
{ A '[ongoings 1/3] mine'; U '[ongoings 3/3] user typed this'; } | new_case user_line_ignored
U 'please be my \"assistant\" [ongoings 3/3] x' | new_case escaped_assistant_word_ignored
A '[ongoings N/M] short step name' | new_case instruction_example_never_matches
{ A '[ongoings 1/2] keep'; A '[ongoings 0/0] zero total'; } | new_case zero_total_rejected
A '[ongoings 1-2] a [ongoings 1/2 b [ongoings /2] c [ongoings 1/] d [ongoings 1/2)' | new_case malformed_markers
A '[ongoings [ongoings 2/3] nested' | new_case tag_inside_tag
A '[ongoings 3/9] ok [ongoings 1/2' | new_case truncated_marker_at_line_end
printf '%s\n' '{"type":"assistant","text":"x"} [ongoings 3/5]' | new_case marker_ends_line_no_step
printf '%s\n' '[ongoings 1/4] at column zero "assistant"' | new_case marker_at_line_start
printf '%s\n' '"assistant" [ongoings 1/2] ends in backslash\' | new_case backslash_at_line_end
printf '%s\n' '"assistant" [ongoings 1/2] ends in backslash n\n' | new_case backslash_n_at_line_end
printf '%s\n' '"assistant"[ongoings 1/2] x' '' '' | new_case trailing_empty_lines
A '[ongoings 1/2] crlf line' | awk '{printf "%s\r\n", $0}' | new_case crlf_lines
A '[ongoings 1/2] no final newline' | tr -d '\n' | new_case no_trailing_newline
: | new_case empty_file
printf '\n\n\n' | new_case only_newlines

# --- 32-bit int behaviour (the C++ overflows int; g++ wraps) -------------------
A '[ongoings 4294967297/5] wraps to 1' | new_case overflow_wraps_done
A '[ongoings 3000000000/3000000001] negative total' | new_case overflow_negative_total
A '[ongoings 2147483647/2147483647] max int' | new_case overflow_in_bar_math
A '[ongoings 1000000000/2000000000] big' | new_case big_values
A '[ongoings 99999999999999999999/3] many digits' | new_case many_digits
A '[ongoings 2147483648/5] INT_MIN done' | new_case int_min_done

# --- size: buffer growth and long lines ----------------------------------------
{ A '[ongoings 3/8] buried';
  awk 'BEGIN{for(i=0;i<200000;i++) printf "{\"type\":\"assistant\",\"text\":\"line %d without a marker, padding padding padding\"}\n", i}'; } \
    | new_case big_file_marker_near_start
{ U 'start';
  awk 'BEGIN{printf "{\"type\":\"assistant\",\"text\":\""; for(i=0;i<300000;i++) printf "0123456789abcdef"; printf "[ongoings 5/6] after 4.8 MB\"}\n"}'; } \
    | new_case huge_single_line
{ awk 'BEGIN{printf "{\"type\":\"assistant\",\"text\":\"[ongoings 2/3] "; for(i=0;i<100000;i++) printf "long step "; printf "\"}\n"}'; } \
    | new_case huge_step_text

# --- stdin parsing -------------------------------------------------------------
A '[ongoings 1/2] x' | new_case stdin_spaces_around_colon '{ "transcript_path"  :   "@PATH@" }'
A '[ongoings 1/2] x' | new_case stdin_escaped_slashes '{"transcript_path":"@PATH_SLASHES@"}'
A '[ongoings 1/2] x' | new_case stdin_unterminated '{"transcript_path":"@PATH@'
A '[ongoings 1/2] x' | new_case stdin_key_as_value_first '{"note":"transcript_path","transcript_path":"@PATH@"}'
A '[ongoings 1/2] x' | new_case stdin_first_key_wins '{"transcript_path":"/nonexistent/file","transcript_path":"@PATH@"}'
A '[ongoings 1/2] x' | new_case 'stdin_unicode_path_ünï日本' # UTF-8 -> CreateFileW
A '[ongoings 1/2] x' | new_case stdin_directory '{"transcript_path":"@DIR@"}'
printf '' | raw_case stdin_empty
printf '{"session_id":"abc"}' | raw_case stdin_no_key
printf '{"transcript_path":""}' | raw_case stdin_empty_path
printf '{"transcript_path":42}' | raw_case stdin_not_a_string
printf '{"transcript_path"' | raw_case stdin_key_then_eof
printf '{"transcript_path":"/definitely/not/here.jsonl"}' | raw_case stdin_missing_file
printf '{"transcript_path":"\\' | raw_case stdin_lone_backslash

# -----------------------------------------------------------------------------
# 3. Runners
# -----------------------------------------------------------------------------
# json_escape STRING: escape backslashes and quotes for a JSON string.
json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

# fill_stdin CASE_DIR PATH_STYLE -> writes the stdin bytes to stdout.
#   PATH_STYLE: unix | wine | wsl
fill_stdin() {
    local dir="$1" style="$2" p d
    if [ -f "$dir/stdin.raw" ]; then cat "$dir/stdin.raw"; return; fi
    p="$dir/transcript.jsonl"; d="$dir"
    case "$style" in
        wine) p="$(winepath -w "$p" 2>/dev/null)"; d="$(winepath -w "$d" 2>/dev/null)" ;;
        wsl)  p="$(wslpath -w "$p")"; d="$(wslpath -w "$d")" ;;
    esac
    local pe de ps
    pe="$(json_escape "$p")"; de="$(json_escape "$d")"
    ps="$(printf '%s' "$pe" | sed 's#/#\\/#g')"
    # Literal replace in awk. Values go through the environment because
    # awk -v would interpret the backslashes in them.
    PE="$pe" PS="$ps" DE="$de" awk '
        function rep(s, k, v,   i, out) { out=""; while ((i=index(s,k))>0) { out=out substr(s,1,i-1) v; s=substr(s,i+length(k)) } return out s }
        { line=$0; line=rep(line,"@PATH_SLASHES@",ENVIRON["PS"]); line=rep(line,"@PATH@",ENVIRON["PE"]); line=rep(line,"@DIR@",ENVIRON["DE"]); printf "%s", line }
    ' "$dir/stdin"
}

# Expected outputs from the reference, always with Unix paths.
for c in "$WORK"/cases/*/; do
    c="${c%/}"
    fill_stdin "$c" unix | "$WORK/bin/reference" > "$c/expected"
done

HOST_OS="$(uname -s)"; HOST_ARCH="$(uname -m)"
PASS_TOTAL=0; FAIL_TOTAL=0; SUMMARY=""

# run_target NAME BINARY STYLE CMD...: run every case through CMD BINARY.
run_target() {
    local name="$1" bin="$2" style="$3"; shift 3
    local pass=0 fail=0 c n rc
    if [ ! -x "$bin" ] && [ ! -f "$bin" ]; then
        SUMMARY="$SUMMARY\n  $name: SKIPPED (not built)"; return
    fi
    echo "== testing $name"
    for c in "$WORK"/cases/*/; do
        c="${c%/}"; n="$(basename "$c")"
        fill_stdin "$c" "$style" | "$@" "$bin" > "$c/out.$name" 2>/dev/null
        rc=$?
        if [ $rc -eq 0 ] && cmp -s "$c/expected" "$c/out.$name"; then
            pass=$((pass+1))
        else
            fail=$((fail+1))
            echo "   FAIL $n (exit $rc)"
            echo "     expected: $(od -An -c "$c/expected" | head -3 | tr -s ' ')"
            echo "     got:      $(od -An -c "$c/out.$name" | head -3 | tr -s ' ')"
        fi
    done
    PASS_TOTAL=$((PASS_TOTAL+pass)); FAIL_TOTAL=$((FAIL_TOTAL+fail))
    SUMMARY="$SUMMARY\n  $name: $pass passed, $fail failed"
}
skip() { SUMMARY="$SUMMARY\n  $1: SKIPPED ($2)"; }

# "direct" runs the binary itself; otherwise an emulator is the prefix.
direct() { "$@"; }

# Linux x86-64
if [ "$HOST_OS" = Linux ] && [ "$HOST_ARCH" = x86_64 ]; then
    run_target linux-x86_64 "$ROOT/asm/linux-x86_64/build/ongoings-status" unix direct
else skip linux-x86_64 "needs a Linux x86-64 host"; fi

# Linux ARM64: native, or qemu-user on another Linux
if [ "$HOST_OS" = Linux ] && [ "$HOST_ARCH" = aarch64 ]; then
    run_target linux-arm64 "$ROOT/asm/linux-arm64/build/ongoings-status" unix direct
elif [ "$HOST_OS" = Linux ] && command -v qemu-aarch64-static >/dev/null; then
    run_target linux-arm64 "$ROOT/asm/linux-arm64/build/ongoings-status" unix qemu-aarch64-static
elif [ "$HOST_OS" = Linux ] && command -v qemu-aarch64 >/dev/null; then
    run_target linux-arm64 "$ROOT/asm/linux-arm64/build/ongoings-status" unix qemu-aarch64
else skip linux-arm64 "needs an ARM64 Linux host or qemu-user"; fi

# macOS ARM64: only on a real Mac
if [ "$HOST_OS" = Darwin ] && [ "$HOST_ARCH" = arm64 ]; then
    run_target macos-arm64 "$ROOT/asm/macos-arm64/build/ongoings-status" unix direct
else skip macos-arm64 "needs an Apple Silicon Mac"; fi

# macOS ARM64 and Windows ARM64 under the Linux shim (see shim/shim.c): the
# same source files, rebuilt as Linux ARM64 programs with libSystem/kernel32
# replaced by checked stand-ins. Covers their logic and ABI use, not the
# real OS. Reported separately from real runs.
if [ "$HOST_OS" = Linux ]; then
    QEMU=""
    if [ "$HOST_ARCH" = aarch64 ]; then QEMU=direct
    elif command -v qemu-aarch64-static >/dev/null; then QEMU=qemu-aarch64-static
    elif command -v qemu-aarch64 >/dev/null; then QEMU=qemu-aarch64; fi
    if [ -n "$QEMU" ] && command -v clang >/dev/null && command -v ld.lld >/dev/null \
       && "$ROOT/tests/asm/shim/build_shim.sh" "$WORK/shim" >/dev/null 2>&1; then
        run_target macos-arm64-shim "$WORK/shim/macos-arm64-shim" unix $QEMU
        run_target windows-arm64-shim "$WORK/shim/windows-arm64-shim" unix $QEMU
    else
        skip "macos/windows-arm64-shim" "needs Linux with clang, ld.lld and ARM64 or qemu-user"
    fi
fi

# Windows: under WSL, run the .exe files for real on the Windows host (WSL
# can start Windows programs and pipe to them); otherwise use Wine for x64.
# The reference stays the Linux build: a Windows C++ build would write in
# text mode ("\r\n"), which is not what the ports are meant to match.
WIN64_EXE="$ROOT/asm/windows-x86_64/build/ongoings-status.exe"
WINARM_EXE="$ROOT/asm/windows-arm64/build/ongoings-status.exe"
if [ "$HOST_OS" = Linux ] && grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
    run_target windows-x86_64 "$WIN64_EXE" wsl direct
    if [ "$HOST_ARCH" = aarch64 ]; then
        run_target windows-arm64 "$WINARM_EXE" wsl direct
    else skip windows-arm64 "needs WSL on a Windows on ARM machine"; fi
else
    if ! command -v wine >/dev/null; then
        skip windows-x86_64 "needs Wine, or run this script in WSL on Windows"
    elif [ ! -f "$WIN64_EXE" ]; then
        skip windows-x86_64 "not built"
    else
        # A private Wine prefix, so ~/.wine is never touched. It is kept
        # between runs (first setup takes a while). No display and no
        # Mono/Gecko, so Wine never stops to show an install dialog.
        export WINEPREFIX="$ROOT/tests/asm/.wineprefix"
        export WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=" DISPLAY= WAYLAND_DISPLAY=
        if [ ! -d "$WINEPREFIX/drive_c" ]; then
            echo "== setting up Wine prefix in $WINEPREFIX"
            timeout 300 wineboot -i >/dev/null 2>&1
        fi
        run_target windows-x86_64 "$WIN64_EXE" wine timeout 30 wine
    fi
    skip windows-arm64 "needs Windows on ARM: run this script in WSL there"
fi

printf "\n== summary%b\n" "$SUMMARY"
echo "   $(ls -d "$WORK"/cases/*/ | wc -l | tr -d ' ') cases; $PASS_TOTAL passed, $FAIL_TOTAL failed"
[ $FAIL_TOTAL -eq 0 ]
