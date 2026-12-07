// =============================================================================
// ongoings status line - Windows ARM64
// GNU-style assembly for clang's integrated assembler (COFF output).
// kernel32.dll only, no C runtime.
//
// Port of src/statusline.cpp. Same behaviour, byte for byte:
//   1. Read all of stdin (Claude Code's session JSON).
//   2. Find "transcript_path", take the string after the next ':' and '"',
//      unescaping a backslash + any character to that character.
//   3. Read the whole transcript file.
//   4. Walk its lines newest first. Skip lines without "assistant" (quotes
//      included). In a line, try every "[ongoings " from the last one back;
//      the first that parses as "[ongoings N/M] step" wins.
//   5. Print  <color><20-cell bar><reset> N/M[ · step]\n  or nothing at all.
//
// The parsing code is the same as asm/linux-arm64/statusline.s; only the
// way we talk to the OS differs.
//
// Integer arithmetic is 32-bit (w registers) and wraps, like the C++ int
// code compiled by g++.
//
// Windows notes:
//   - Files are read and written as raw bytes (no CRLF translation), so the
//     output is identical to the Linux build, "\n" line end included.
//   - The path from the JSON is UTF-8. It is converted to UTF-16 and opened
//     with CreateFileW, so non-ASCII paths work whatever the code page.
//   - The file is opened with read/write/delete sharing, because Claude Code
//     keeps appending to the transcript while we read it.
//
// Windows ARM64 calling convention for the kernel32 calls:
//   arguments in x0-x7 (every call here fits), result in x0; a call may
//   change x0-x17 and x30 (lr); x19-x28 and x29 are preserved; x18 points
//   at the thread's TEB and is never touched; sp stays a multiple of 16.
//
// Register map for the main program (all preserved across calls):
//   x19  start of stdin buffer       x20  length of stdin
//   x21  start of transcript buffer  x22  length of transcript
//   x23  end of the current line (index, exclusive)
//   x24  start of the current line (index)
//   x25  position of the "[ongoings " being tried
// =============================================================================

    .equ STD_INPUT_HANDLE, -10
    .equ STD_OUTPUT_HANDLE, -11
    .equ CP_UTF8, 65001
    .equ GENERIC_READ, 0x80000000
    .equ FILE_SHARE_ALL, 7	// READ | WRITE | DELETE
    .equ OPEN_EXISTING, 3
    .equ FILE_ATTRIBUTE_NORMAL, 0x80
    .equ MAX_IO, 0x40000000	// ReadFile/WriteFile take a 32-bit count
    .equ INITIAL_CAP, 65536	// first buffer size; doubled when full

    .equ KEY_LEN, 17	// length of "transcript_path" with quotes
    .equ ASST_LEN, 11	// length of "assistant" with quotes
    .equ TAG_LEN, 10	// length of "[ongoings "

// ADDR reg, sym: put the address of a label in a register (PC-relative).
.macro ADDR reg, sym
    adrp    \reg, \sym
    add     \reg, \reg, :lo12:\sym
.endm

// API name: call a kernel32 function through its import table entry
// (__imp_<name>, filled in by the Windows loader). x16 is a scratch
// register the ABI sets aside for exactly this kind of call sequence.
.macro API name
    adrp    x16, __imp_\name
    ldr     x16, [x16, :lo12:__imp_\name]
    blr     x16
.endm

// =============================================================================
// Read-only data: the strings we search for and the pieces of the output.
// =============================================================================
    .section .rdata,"dr"
key:        .ascii "\"transcript_path\""    // JSON key to look up in stdin
asst:       .ascii "\"assistant\""          // a line must contain this
tag:        .ascii "[ongoings "             // start of a progress marker
green:      .ascii "\033[32m"               // 5 bytes, when N == M
cyan:       .ascii "\033[36m"               // 5 bytes, otherwise
reset:      .ascii "\033[0m "               // reset + space, 5 bytes
cell_full:  .byte 0xE2, 0x96, 0x88          // U+2588 FULL BLOCK, UTF-8
cell_empty: .byte 0xE2, 0x96, 0x91          // U+2591 LIGHT SHADE, UTF-8
sep:        .byte ' ', 0xC2, 0xB7, ' '      // " · " (middle dot is 2 bytes)
newline:    .byte 10

// =============================================================================
// Writable data: the parsed marker and the output line we build.
// =============================================================================
    .bss
    .balign 8
step_ptr:   .skip 8                 // address of the step text
step_len:   .skip 8                 // its length in bytes
done:       .skip 4                 // N from the marker (int32)
total:      .skip 4                 // M from the marker (int32)
outbuf:     .skip 128               // color+bar+reset+"N/M"+" · "+"\n" < 128

    .text
    .balign 4
    .global start

// =============================================================================
// start: program entry (set with /entry:start). Windows calls it like a
// function. We never return; the program ends with ExitProcess.
// =============================================================================
start:
    // ---- 1. read all of stdin into a buffer ---------------------------------
    mov     w0, #STD_INPUT_HANDLE
    API     GetStdHandle            // x0 = stdin handle
    bl      read_all                // -> x0 = buffer, x1 = length
    mov     x19, x0
    mov     x20, x1

    // ---- 2a. p = find("\"transcript_path\"") -------------------------------
    mov     x0, x19                 // haystack
    mov     x1, x20                 // end index
    mov     x2, #0                  // search from index 0
    ADDR    x3, key                 // needle
    mov     x4, #KEY_LEN
    bl      find                    // -> x0 = index, or -1
    tbnz    x0, #63, exit           // key missing: print nothing

    // ---- 2b. p = find(':', p + KEY_LEN) ------------------------------------
    add     x2, x0, #KEY_LEN
    mov     w3, #':'
    bl      find_byte
    tbnz    x0, #63, exit

    // ---- 2c. p = find('"', p) -------------------------------------------------
    mov     x2, x0                  // the C++ starts at the ':' itself
    mov     w3, #'"'
    bl      find_byte
    tbnz    x0, #63, exit

    // ---- 2d. unescape the string value in place ------------------------------
    // The value starts at p+1. We write the unescaped bytes starting at p
    // (over the opening quote). Every output byte uses up at least one input
    // byte, so the write position always stays behind the read position.
    mov     x9, x0                  // x9  = p, where the path will start
    mov     x10, x0                 // x10 = write index (dst)
    add     x11, x0, #1             // x11 = read index  (src)
unesc:
    cmp     x11, x20                // ran off the end of stdin?
    b.hs    unesc_done              //   then keep what we have (like the C++)
    ldrb    w12, [x19, x11]
    cmp     w12, #'\\'              // backslash?
    b.ne    unesc_plain
    add     x13, x11, #1
    cmp     x13, x20                // is there a byte after it?
    b.hs    unesc_plain             //   no: the backslash is kept as is
    ldrb    w12, [x19, x13]         // yes: copy the next byte literally
    strb    w12, [x19, x10]
    add     x10, x10, #1
    add     x11, x11, #2
    b       unesc
unesc_plain:
    cmp     w12, #'"'               // closing quote ends the value
    b.eq    unesc_done
    strb    w12, [x19, x10]         // ordinary byte: copy it
    add     x10, x10, #1
    add     x11, x11, #1
    b       unesc
unesc_done:
    // The path is [x9, x10). An empty path means "do nothing".
    cmp     x10, x9
    b.eq    exit
    strb    wzr, [x19, x10]         // NUL-terminate the UTF-8 path

    // ---- 3. open the transcript and read it all ------------------------------
    add     x26, x19, x9            // x26 = UTF-8 path

    // 3a. How many UTF-16 units does the path need (terminator included)?
    //     n = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0)
    mov     w0, #CP_UTF8
    mov     w1, #0
    mov     x2, x26
    mov     w3, #-1                 // -1 = path is NUL-terminated
    mov     x4, #0                  // no output buffer yet
    mov     w5, #0                  // 0 = just measure
    API     MultiByteToWideChar
    cbz     w0, exit
    mov     w27, w0                 // x27 = n

    // 3b. wide = HeapAlloc(GetProcessHeap(), 0, n * 2)
    API     GetProcessHeap
    mov     w1, #0
    lsl     x2, x27, #1
    API     HeapAlloc               // heap handle is already in x0
    cbz     x0, exit
    mov     x28, x0                 // x28 = UTF-16 path buffer

    // 3c. Convert: MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, n)
    mov     w0, #CP_UTF8
    mov     w1, #0
    mov     x2, x26
    mov     w3, #-1
    mov     x4, x28
    mov     w5, w27
    API     MultiByteToWideChar
    cbz     w0, exit

    // 3d. h = CreateFileW(wide, GENERIC_READ, share all, NULL,
    //                     OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL)
    mov     x0, x28
    mov     w1, #GENERIC_READ
    mov     w2, #FILE_SHARE_ALL
    mov     x3, #0                  // no security attributes
    mov     w4, #OPEN_EXISTING
    mov     w5, #FILE_ATTRIBUTE_NORMAL
    mov     x6, #0                  // no template file
    API     CreateFileW
    cmn     x0, #1                  // INVALID_HANDLE_VALUE is -1
    b.eq    exit                    // can't open (missing, a folder...): quiet

    // 3e. read it all
    bl      read_all                // handle is already in x0
    mov     x21, x0
    mov     x22, x1

    // ---- 4. walk the lines, newest first -------------------------------------
    // std::getline splits on '\n' and does not produce an empty line after a
    // final '\n'. So: an empty file has no lines, and a trailing '\n' is
    // dropped before we start.
    mov     x23, x22                // x23 = end of the last line
    cbz     x23, exit               // empty file: no lines
    sub     x9, x23, #1
    ldrb    w9, [x21, x9]
    cmp     w9, #10
    b.ne    line
    sub     x23, x23, #1            // drop the final '\n'

line:
    // -- find this line's start: step back to just after the previous '\n'
    mov     x24, x23
find_start:
    cbz     x24, have_line
    sub     x9, x24, #1
    ldrb    w9, [x21, x9]
    cmp     w9, #10
    b.eq    have_line
    sub     x24, x24, #1
    b       find_start
have_line:
    // The line is [x24, x23).

    // -- skip it unless it contains "assistant" (with the quotes)
    mov     x0, x21
    mov     x1, x23                 // search only up to the end of the line
    mov     x2, x24                 // from the line start
    ADDR    x3, asst
    mov     x4, #ASST_LEN
    bl      find
    tbnz    x0, #63, next_line

    // -- try each "[ongoings " in the line, last one first
    sub     x9, x23, x24
    cmp     x9, #TAG_LEN            // line shorter than the tag?
    b.lo    next_line
    sub     x25, x23, #TAG_LEN      // x25 = last possible tag position
try_pos:
    // compare the 10 bytes at x25 with "[ongoings "
    add     x0, x21, x25
    ADDR    x1, tag
    mov     x2, #TAG_LEN
cmp_tag:
    ldrb    w3, [x0], #1            // load and advance both pointers
    ldrb    w4, [x1], #1
    cmp     w3, w4
    b.ne    prev_pos                // mismatch: not a tag here
    subs    x2, x2, #1
    b.ne    cmp_tag
    mov     x0, x25
    bl      parse_marker            // -> w0 = 1 if it parsed
    cbnz    w0, print               // found the marker to show
prev_pos:
    cmp     x25, x24                // tried the line start already?
    b.eq    next_line
    sub     x25, x25, #1
    b       try_pos

next_line:
    cbz     x24, exit               // that was the first line: no marker
    sub     x23, x24, #1            // previous line ends at the '\n' before
    b       line

// =============================================================================
// print: build and write the status line for done/total/step.
//   Register use: w6 = done, w7 = total, w10 = filled, w11 = cell index.
// =============================================================================
print:
    ADDR    x9, done
    ldr     w6, [x9]
    ADDR    x9, total
    ldr     w7, [x9]
    ADDR    x0, outbuf              // x0 = output write pointer

    // ---- color: green when done == total, else cyan --------------------------
    ADDR    x1, cyan
    ADDR    x2, green
    cmp     w6, w7
    csel    x1, x2, x1, eq
    mov     x2, #5
    bl      copy

    // ---- filled = done * 20 / total (int32, truncating) ----------------------
    mov     w9, #20
    mul     w10, w6, w9             // 32-bit multiply, wraps like the C++
    sdiv    w10, w10, w7            // signed divide, rounds toward zero

    // ---- 20 cells: full while i < filled, then light shade ---------------------
    mov     w11, #0
bar:
    ADDR    x1, cell_empty
    ADDR    x2, cell_full
    cmp     w11, w10                // signed compare, like int i < int filled
    csel    x1, x2, x1, lt
    mov     x2, #3                  // each cell is 3 UTF-8 bytes
    bl      copy
    add     w11, w11, #1
    cmp     w11, #20
    b.lt    bar

    // ---- reset color + space, then "N/M" ---------------------------------------
    ADDR    x1, reset
    mov     x2, #5
    bl      copy
    mov     w1, w6
    bl      put_int
    mov     w9, #'/'
    strb    w9, [x0], #1
    mov     w1, w7
    bl      put_int

    // ---- no step text: finish the line here ------------------------------------
    ADDR    x9, step_len
    ldr     x9, [x9]
    cbnz    x9, with_step
    mov     w9, #10
    strb    w9, [x0], #1
    ADDR    x1, outbuf
    sub     x2, x0, x1
    bl      write_all
    b       exit

    // ---- with step text: " · " + step + "\n" -----------------------------------
    // The step can be any length, so it is written straight from the
    // transcript buffer instead of being copied into outbuf.
with_step:
    ADDR    x1, sep
    mov     x2, #4
    bl      copy
    ADDR    x1, outbuf
    sub     x2, x0, x1
    bl      write_all               // prefix
    ADDR    x9, step_ptr
    ldr     x1, [x9]
    ADDR    x9, step_len
    ldr     x2, [x9]
    bl      write_all               // step
    ADDR    x1, newline
    mov     x2, #1
    bl      write_all               // "\n"
    // fall through

// =============================================================================
// exit: always status 0, like the C++ main.
// =============================================================================
exit:
    mov     w0, #0
    API     ExitProcess             // does not return

// =============================================================================
// parse_marker
//   In:  x0 = index of "[ongoings " in the transcript (x21), x23 = line end
//   Out: w0 = 1 and done/total/step_ptr/step_len filled in, or w0 = 0
//   Mirrors parse_marker() in the C++: digits '/' digits ']' spaces step.
//   Leaf function. Clobbers x0-x7, x9, x10.
// =============================================================================
parse_marker:
    add     x1, x0, #TAG_LEN        // x1 = i, just after the tag
    mov     w5, #10                 // constant for the multiply

    // ---- N: one or more digits -----------------------------------------------
    mov     x2, x1                  // remember where the digits start
    mov     w3, #0                  // value
pm_n_digit:
    cmp     x1, x23
    b.hs    pm_n_end
    ldrb    w4, [x21, x1]
    sub     w4, w4, #'0'
    cmp     w4, #9                  // unsigned: catches below '0' too
    b.hi    pm_n_end
    madd    w3, w3, w5, w4          // v = v * 10 + digit, 32-bit wrap
    add     x1, x1, #1
    b       pm_n_digit
pm_n_end:
    cmp     x1, x2                  // no digits?
    b.eq    pm_fail
    mov     w6, w3                  // w6 = done

    // ---- '/' ---------------------------------------------------------------------
    cmp     x1, x23
    b.hs    pm_fail
    ldrb    w4, [x21, x1]
    cmp     w4, #'/'
    b.ne    pm_fail
    add     x1, x1, #1

    // ---- M: one or more digits, and M > 0 ----------------------------------------
    mov     x2, x1
    mov     w3, #0
pm_m_digit:
    cmp     x1, x23
    b.hs    pm_m_end
    ldrb    w4, [x21, x1]
    sub     w4, w4, #'0'
    cmp     w4, #9
    b.hi    pm_m_end
    madd    w3, w3, w5, w4
    add     x1, x1, #1
    b       pm_m_digit
pm_m_end:
    cmp     x1, x2
    b.eq    pm_fail
    cmp     w3, #0                  // total <= 0 (signed) is rejected
    b.le    pm_fail
    mov     w7, w3                  // w7 = total

    // ---- ']' -----------------------------------------------------------------------
    cmp     x1, x23
    b.hs    pm_fail
    ldrb    w4, [x21, x1]
    cmp     w4, #']'
    b.ne    pm_fail
    add     x1, x1, #1

    // ---- skip spaces -----------------------------------------------------------------
pm_skip_sp:
    cmp     x1, x23
    b.hs    pm_step_start
    ldrb    w4, [x21, x1]
    cmp     w4, #' '
    b.ne    pm_step_start
    add     x1, x1, #1
    b       pm_skip_sp

    // ---- step: up to a '"', a backslash followed by 'n', or the line end --------
pm_step_start:
    mov     x2, x1                  // x2 = step start
pm_step:
    cmp     x1, x23
    b.hs    pm_step_end
    ldrb    w4, [x21, x1]
    cmp     w4, #'"'
    b.eq    pm_step_end
    cmp     w4, #'\\'
    b.ne    pm_step_next
    add     x9, x1, #1              // backslash: is the next byte an 'n'?
    cmp     x9, x23
    b.hs    pm_step_next            //   no next byte: keep the backslash
    ldrb    w4, [x21, x9]
    cmp     w4, #'n'
    b.eq    pm_step_end             //   "\n" escape ends the step
pm_step_next:
    add     x1, x1, #1
    b       pm_step
pm_step_end:

    // ---- clamp: done > total becomes total ----------------------------------------
    cmp     w6, w7
    csel    w6, w7, w6, gt

    // ---- store the result ----------------------------------------------------------
    ADDR    x9, done
    str     w6, [x9]
    ADDR    x9, total
    str     w7, [x9]
    ADDR    x9, step_ptr
    add     x10, x21, x2
    str     x10, [x9]
    ADDR    x9, step_len
    sub     x10, x1, x2
    str     x10, [x9]
    mov     w0, #1
    ret
pm_fail:
    mov     w0, #0
    ret

// =============================================================================
// find: naive substring search.
//   In:  x0 = haystack, x1 = end index (search stops there), x2 = start
//        index, x3 = needle, x4 = needle length (> 0)
//   Out: x0 = index of the first match at or after x2, or -1
//   Leaf function. Clobbers x2, x5-x7, x9.
// =============================================================================
find:
    subs    x5, x1, x4              // x5 = last index a match could start at
    b.lo    find_none               // haystack shorter than needle
find_outer:
    cmp     x2, x5
    b.hi    find_none
    mov     x6, #0                  // x6 = offset into needle
find_inner:
    add     x7, x2, x6              // compare haystack[x2 + x6] ...
    ldrb    w7, [x0, x7]
    ldrb    w9, [x3, x6]            // ... with needle[x6]
    cmp     w7, w9
    b.ne    find_advance
    add     x6, x6, #1
    cmp     x6, x4
    b.lo    find_inner
    mov     x0, x2                  // whole needle matched
    ret
find_advance:
    add     x2, x2, #1
    b       find_outer
find_none:
    mov     x0, #-1
    ret

// =============================================================================
// find_byte: find byte w3 in the stdin buffer (x19, length x20), starting
// at index x2.  Out: x0 = index, or -1.  Leaf. Clobbers x0, w4.
// =============================================================================
find_byte:
    mov     x0, x2
fb_loop:
    cmp     x0, x20
    b.hs    fb_none
    ldrb    w4, [x19, x0]
    cmp     w4, w3
    b.eq    fb_found
    add     x0, x0, #1
    b       fb_loop
fb_found:
    ret
fb_none:
    mov     x0, #-1
    ret

// =============================================================================
// copy: copy x2 bytes from x1 to x0; x0 ends just past them.
//   Leaf. Clobbers x1, x2, w3.
// =============================================================================
copy:
    ldrb    w3, [x1], #1
    strb    w3, [x0], #1
    subs    x2, x2, #1
    b.ne    copy
    ret

// =============================================================================
// put_int: write w1 as a signed decimal number at x0; x0 ends past it.
//   Leaf. Uses 16 bytes of stack. Clobbers w1-w5, x2, x3.
// =============================================================================
put_int:
    sub     sp, sp, #16             // scratch for up to 10 digits
    tbz     w1, #31, pi_positive
    mov     w2, #'-'
    strb    w2, [x0], #1
    neg     w1, w1                  // as unsigned this is right even for
                                    // INT_MIN (0x80000000 -> 2147483648)
pi_positive:
    add     x2, sp, #16             // digits are stored backwards from here
    mov     w4, #10
pi_digit:
    udiv    w3, w1, w4              // w3 = w1 / 10
    msub    w5, w3, w4, w1          // w5 = w1 - w3 * 10 = remainder
    add     w5, w5, #'0'
    strb    w5, [x2, #-1]!          // pre-decrement, then store
    mov     w1, w3
    cbnz    w1, pi_digit
    add     x3, sp, #16
pi_copy:                            // copy the digits forwards into x0
    cmp     x2, x3
    b.hs    pi_done
    ldrb    w5, [x2], #1
    strb    w5, [x0], #1
    b       pi_copy
pi_done:
    add     sp, sp, #16
    ret

// =============================================================================
// write_all: write x2 bytes from x1 to stdout, retrying short writes.
//   Saves and restores the callee-saved registers it uses.
//   Stack frame: [sp] fp, lr; [sp+16] x19, x20; [sp+32] x21; [sp+40] count
// =============================================================================
write_all:
    stp     x29, x30, [sp, #-48]!
    mov     x29, sp
    stp     x19, x20, [sp, #16]
    str     x21, [sp, #32]
    mov     x19, x1                 // x19 = next byte to write
    mov     x20, x2                 // x20 = bytes left
    mov     w0, #STD_OUTPUT_HANDLE
    API     GetStdHandle
    mov     x21, x0                 // x21 = stdout handle
wa_loop:
    cbz     x20, wa_done
    // WriteFile(handle, buf, min(left, MAX_IO), &written, NULL)
    mov     x0, x21
    mov     x1, x19
    mov     x2, x20
    mov     x9, #MAX_IO
    cmp     x2, x9
    csel    x2, x9, x2, hi
    add     x3, sp, #40             // &written
    str     wzr, [sp, #40]
    mov     x4, #0                  // no OVERLAPPED
    API     WriteFile
    cbz     w0, wa_done             // error: give up quietly
    ldr     w0, [sp, #40]           // bytes written (zero-extends into x0)
    cbz     w0, wa_done
    add     x19, x19, x0
    sub     x20, x20, x0
    b       wa_loop
wa_done:
    ldr     x21, [sp, #32]
    ldp     x19, x20, [sp, #16]
    ldp     x29, x30, [sp], #48
    ret

// =============================================================================
// read_all: read a handle to EOF into a growing heap buffer.
//   In:  x0 = handle
//   Out: x0 = buffer, x1 = bytes read
//   The buffer starts at 64 KiB and doubles with HeapReAlloc whenever it
//   fills. A read error (including a closed pipe) counts as end of file.
//   If memory runs out, exit quietly.
//   Stack frame: [sp] fp, lr; [sp+16] x19-x22; [sp+48] x23; [sp+56] count
// =============================================================================
read_all:
    stp     x29, x30, [sp, #-64]!
    mov     x29, sp
    stp     x19, x20, [sp, #16]
    stp     x21, x22, [sp, #32]
    str     x23, [sp, #48]
    mov     x19, x0                 // x19 = handle

    // ---- buffer = HeapAlloc(GetProcessHeap(), 0, INITIAL_CAP) --------------------
    API     GetProcessHeap
    mov     x23, x0                 // x23 = heap
    mov     w1, #0
    mov     x2, #INITIAL_CAP
    API     HeapAlloc
    cbz     x0, exit
    mov     x20, x0                 // x20 = buffer
    mov     x21, #INITIAL_CAP       // x21 = capacity
    mov     x22, #0                 // x22 = length so far

ra_loop:
    // ---- grow when full: HeapReAlloc(heap, 0, buf, cap * 2) ----------------------
    cmp     x22, x21
    b.lo    ra_space
    mov     x0, x23
    mov     w1, #0
    mov     x2, x20
    lsl     x3, x21, #1
    API     HeapReAlloc
    cbz     x0, exit
    mov     x20, x0
    lsl     x21, x21, #1

ra_space:
    // ---- ReadFile(handle, buf + len, min(cap - len, MAX_IO), &got, NULL) ---------
    mov     x0, x19
    add     x1, x20, x22
    sub     x2, x21, x22
    mov     x9, #MAX_IO
    cmp     x2, x9
    csel    x2, x9, x2, hi
    add     x3, sp, #56             // &got
    str     wzr, [sp, #56]
    mov     x4, #0                  // no OVERLAPPED
    API     ReadFile
    cbz     w0, ra_eof              // failure (e.g. broken pipe) = EOF
    ldr     w0, [sp, #56]           // bytes read (zero-extends into x0)
    cbz     w0, ra_eof              // 0 bytes = EOF
    add     x22, x22, x0
    b       ra_loop

ra_eof:
    mov     x0, x20
    mov     x1, x22
    ldr     x23, [sp, #48]
    ldp     x21, x22, [sp, #32]
    ldp     x19, x20, [sp, #16]
    ldp     x29, x30, [sp], #64
    ret
