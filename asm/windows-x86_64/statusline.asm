; =============================================================================
; ongoings status line - Windows x86-64
; NASM syntax, kernel32.dll only, no C runtime.
;
; Port of src/statusline.cpp. Same behaviour, byte for byte:
;   1. Read all of stdin (Claude Code's session JSON).
;   2. Find "transcript_path", take the string after the next ':' and '"',
;      unescaping a backslash + any character to that character.
;   3. Read the whole transcript file.
;   4. Walk its lines newest first. Skip lines without "assistant" (quotes
;      included). In a line, try every "[ongoings " from the last one back;
;      the first that parses as "[ongoings N/M] step" wins.
;   5. Print  <color><20-cell bar><reset> N/M[ · step]\n  or nothing at all.
;
; Windows notes:
;   - Files are read and written as raw bytes (no CRLF translation), so the
;     output is identical to the Linux build, "\n" line end included.
;   - The path from the JSON is UTF-8. It is converted to UTF-16 and opened
;     with CreateFileW, so non-ASCII paths work whatever the code page.
;   - The file is opened with read/write/delete sharing, because Claude Code
;     keeps appending to the transcript while we read it.
;
; Win64 calling convention, which every kernel32 call below follows:
;   arguments in rcx, rdx, r8, r9, then on the stack at [rsp+32], [rsp+40]...
;   the caller reserves 32 bytes of "shadow space" at [rsp..rsp+31];
;   rsp must be a multiple of 16 at the call instruction;
;   rax, rcx, rdx, r8-r11 may be changed by the call; rbx, rbp, rsi, rdi,
;   r12-r15 are preserved.
;
; Register map for the main program (all preserved across API calls):
;   r12  start of stdin buffer       r13  length of stdin
;   r14  start of transcript buffer  r15  length of transcript
;   rbx  end of the current line (index, exclusive)
;   rbp  start of the current line (index)
; =============================================================================

bits 64
default rel                         ; every [label] is RIP-relative

; ---- kernel32 functions, called through the import table ---------------------
extern __imp_GetStdHandle
extern __imp_ReadFile
extern __imp_WriteFile
extern __imp_CreateFileW
extern __imp_MultiByteToWideChar
extern __imp_GetProcessHeap
extern __imp_HeapAlloc
extern __imp_HeapReAlloc
extern __imp_ExitProcess

; ---- constants ---------------------------------------------------------------
%define STD_INPUT_HANDLE    -10
%define STD_OUTPUT_HANDLE   -11
%define CP_UTF8             65001
%define GENERIC_READ        0x80000000
%define FILE_SHARE_ALL      7           ; READ | WRITE | DELETE
%define OPEN_EXISTING       3
%define FILE_ATTRIBUTE_NORMAL 0x80
%define INVALID_HANDLE      -1
%define INITIAL_CAP         65536       ; first buffer size; doubled when full
%define MAX_IO              0x40000000  ; ReadFile/WriteFile take a 32-bit count

; =============================================================================
; Read-only data: the strings we search for and the pieces of the output.
; =============================================================================
section .rdata
key:        db '"transcript_path"'      ; JSON key to look up in stdin
key_len     equ $ - key
asst:       db '"assistant"'            ; a line must contain this to count
asst_len    equ $ - asst
tag:        db '[ongoings '             ; start of a progress marker
tag_len     equ $ - tag
green:      db 27, '[32m'               ; ESC[32m  (5 bytes) when N == M
cyan:       db 27, '[36m'               ; ESC[36m  (5 bytes) otherwise
reset:      db 27, '[0m '               ; ESC[0m + space (5 bytes)
cell_full:  db 0xE2, 0x96, 0x88         ; U+2588 FULL BLOCK, UTF-8
cell_empty: db 0xE2, 0x96, 0x91         ; U+2591 LIGHT SHADE, UTF-8
sep:        db ' ', 0xC2, 0xB7, ' '     ; " · " (middle dot is 2 bytes)
newline:    db 10

; =============================================================================
; Writable data: the parsed marker and the output line we build.
; =============================================================================
section .bss
done:       resd 1                  ; N from the marker (int32)
total:      resd 1                  ; M from the marker (int32)
step_ptr:   resq 1                  ; address of the step text
step_len:   resq 1                  ; its length in bytes
outbuf:     resb 128                ; color+bar+reset+"N/M"+" · "+"\n" < 128

section .text
global start

; =============================================================================
; start: program entry (set with /entry:start). Windows calls it like a
; function, so rsp is 8 below a multiple of 16 here. We never return; the
; program ends with ExitProcess.
; =============================================================================
start:
    sub     rsp, 72                 ; 32 shadow + 3 stack args + pad: rsp is
                                    ; now a multiple of 16 for every call

    ; ---- 1. read all of stdin into a buffer --------------------------------
    mov     ecx, STD_INPUT_HANDLE
    call    [rel __imp_GetStdHandle]
    mov     rcx, rax                ; handle
    call    read_all                ; -> rax = buffer, rdx = length
    mov     r12, rax
    mov     r13, rdx

    ; ---- 2a. p = find("\"transcript_path\"") ---------------------------------
    mov     rdi, r12                ; haystack
    mov     rsi, r13                ; haystack length
    xor     edx, edx                ; search from index 0
    lea     rcx, [key]              ; needle
    mov     r8d, key_len
    call    find                    ; -> rax = index, or -1
    test    rax, rax
    js      exit                    ; key missing: print nothing

    ; ---- 2b. p = find(':', p + key_len) --------------------------------------
    lea     rdx, [rax + key_len]
    call    find_byte_colon         ; -> rax = index, or -1
    test    rax, rax
    js      exit

    ; ---- 2c. p = find('"', p) -------------------------------------------------
    mov     rdx, rax                ; the C++ starts at the ':' itself
    call    find_byte_quote
    test    rax, rax
    js      exit

    ; ---- 2d. unescape the string value in place --------------------------------
    ; The value starts at p+1. We write the unescaped bytes starting at p
    ; (over the opening quote). Every output byte uses up at least one input
    ; byte, so the write position always stays behind the read position.
    mov     r9, rax                 ; r9  = p, where the path will start
    mov     rdi, rax                ; rdi = write index (dst)
    lea     rsi, [rax + 1]          ; rsi = read index  (src)
.unesc:
    cmp     rsi, r13                ; ran off the end of stdin?
    jae     .unesc_done             ;   then keep what we have (like the C++)
    movzx   eax, byte [r12 + rsi]
    cmp     al, '\'                 ; backslash?
    jne     .unesc_plain
    lea     rcx, [rsi + 1]
    cmp     rcx, r13                ; is there a byte after it?
    jae     .unesc_plain            ;   no: the backslash is kept as is
    movzx   eax, byte [r12 + rcx]   ; yes: copy the next byte literally
    mov     [r12 + rdi], al
    inc     rdi
    add     rsi, 2
    jmp     .unesc
.unesc_plain:
    cmp     al, '"'                 ; closing quote ends the value
    je      .unesc_done
    mov     [r12 + rdi], al         ; ordinary byte: copy it
    inc     rdi
    inc     rsi
    jmp     .unesc
.unesc_done:
    ; The path is [r9, rdi): r9 still holds the opening quote's index.
    ; An empty path means "do nothing", like the C++.
    cmp     rdi, r9
    je      exit
    mov     byte [r12 + rdi], 0     ; NUL-terminate the UTF-8 path
    lea     r14, [r12 + r9]         ; r14 = path (free until step 3 ends)

    ; ---- 3. open the transcript and read it all --------------------------------
    ; 3a. How many UTF-16 units does the path need (terminator included)?
    ;     n = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0)
    mov     ecx, CP_UTF8
    xor     edx, edx
    mov     r8, r14
    mov     r9d, -1                 ; -1 = path is NUL-terminated
    mov     qword [rsp + 32], 0     ; output buffer: none yet
    mov     qword [rsp + 40], 0     ; output size: 0 = just measure
    call    [rel __imp_MultiByteToWideChar]
    test    eax, eax
    jz      exit
    mov     ebx, eax                ; rbx = n

    ; 3b. wide = HeapAlloc(GetProcessHeap(), 0, n * 2)
    call    [rel __imp_GetProcessHeap]
    mov     rcx, rax
    xor     edx, edx
    lea     r8, [rbx * 2]
    call    [rel __imp_HeapAlloc]
    test    rax, rax
    jz      exit
    mov     rbp, rax                ; rbp = UTF-16 path buffer

    ; 3c. Convert: MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, n)
    mov     ecx, CP_UTF8
    xor     edx, edx
    mov     r8, r14
    mov     r9d, -1
    mov     [rsp + 32], rbp
    mov     [rsp + 40], rbx
    call    [rel __imp_MultiByteToWideChar]
    test    eax, eax
    jz      exit

    ; 3d. h = CreateFileW(wide, GENERIC_READ, share all, NULL,
    ;                     OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL)
    mov     rcx, rbp
    mov     edx, GENERIC_READ
    mov     r8d, FILE_SHARE_ALL
    xor     r9d, r9d                ; no security attributes
    mov     qword [rsp + 32], OPEN_EXISTING
    mov     qword [rsp + 40], FILE_ATTRIBUTE_NORMAL
    mov     qword [rsp + 48], 0     ; no template file
    call    [rel __imp_CreateFileW]
    cmp     rax, INVALID_HANDLE
    je      exit                    ; can't open (missing, a folder...): quiet

    ; 3e. read it all
    mov     rcx, rax
    call    read_all                ; -> rax = buffer, rdx = length
    mov     r14, rax
    mov     r15, rdx

    ; ---- 4. walk the lines, newest first ---------------------------------------
    ; std::getline splits on '\n' and does not produce an empty line after a
    ; final '\n'. So: an empty file has no lines, and a trailing '\n' is
    ; dropped before we start.
    mov     rbx, r15                ; rbx = end of the last line
    test    rbx, rbx
    jz      exit                    ; empty file: no lines
    cmp     byte [r14 + rbx - 1], 10
    jne     .line
    dec     rbx                     ; drop the final '\n'

.line:
    ; -- find this line's start: step back to just after the previous '\n'
    mov     rbp, rbx
.find_start:
    test    rbp, rbp
    jz      .have_line
    cmp     byte [r14 + rbp - 1], 10
    je      .have_line
    dec     rbp
    jmp     .find_start
.have_line:
    ; The line is [rbp, rbx).

    ; -- skip it unless it contains "assistant" (with the quotes)
    mov     rdi, r14
    mov     rsi, rbx                ; search only up to the end of the line
    mov     rdx, rbp                ; from the line start
    lea     rcx, [asst]
    mov     r8d, asst_len
    call    find
    test    rax, rax
    js      .next_line

    ; -- try each "[ongoings " in the line, last one first
    mov     rax, rbx
    sub     rax, rbp
    cmp     rax, tag_len            ; line shorter than the tag?
    jb      .next_line
    lea     r10, [rbx - tag_len]    ; r10 = last possible tag position
.try_pos:
    ; compare the 10 bytes at r10 with "[ongoings "
    lea     rsi, [r14 + r10]
    lea     rdi, [tag]
    mov     ecx, tag_len
    repe    cmpsb                   ; ZF=1 if all bytes matched
    jne     .prev_pos
    mov     rdi, r10
    call    parse_marker            ; -> eax = 1 if it parsed
    test    eax, eax
    jnz     print                   ; found the marker to show
.prev_pos:
    cmp     r10, rbp                ; tried the line start already?
    je      .next_line
    dec     r10
    jmp     .try_pos

.next_line:
    test    rbp, rbp                ; that was the first line?
    jz      exit                    ;   then there is no marker anywhere
    lea     rbx, [rbp - 1]          ; previous line ends at the '\n' before
    jmp     .line

; =============================================================================
; print: build and write the status line for done/total/step.
; =============================================================================
print:
    lea     rdi, [outbuf]           ; rdi = output write pointer

    ; ---- color: green when done == total, else cyan ---------------------------
    mov     eax, [done]
    lea     rsi, [cyan]
    lea     rcx, [green]
    cmp     eax, [total]
    cmove   rsi, rcx
    mov     ecx, 5
    rep     movsb

    ; ---- filled = done * 20 / total (int32, truncating) ------------------------
    mov     eax, [done]
    imul    eax, eax, 20            ; 32-bit multiply, wraps like the C++
    cdq                             ; sign-extend eax into edx:eax
    idiv    dword [total]           ; eax = quotient (total > 0, no trap)
    mov     r8d, eax                ; r8d = filled

    ; ---- 20 cells: full while i < filled, then light shade ---------------------
    xor     r9d, r9d                ; r9d = i
.bar:
    lea     rsi, [cell_empty]
    lea     rcx, [cell_full]
    cmp     r9d, r8d                ; signed compare, like int i < int filled
    cmovl   rsi, rcx
    mov     ecx, 3                  ; each cell is 3 UTF-8 bytes
    rep     movsb
    inc     r9d
    cmp     r9d, 20
    jl      .bar

    ; ---- reset color + space, then "N/M" ---------------------------------------
    lea     rsi, [reset]
    mov     ecx, 5
    rep     movsb
    mov     eax, [done]
    call    put_int
    mov     byte [rdi], '/'
    inc     rdi
    mov     eax, [total]
    call    put_int

    ; ---- no step text: finish the line here -------------------------------------
    cmp     qword [step_len], 0
    jne     .with_step
    mov     byte [rdi], 10
    inc     rdi
    lea     rsi, [outbuf]
    mov     rdx, rdi
    sub     rdx, rsi
    call    write_all
    jmp     exit

    ; ---- with step text: " · " + step + "\n" -------------------------------------
    ; The step can be any length, so it is written straight from the
    ; transcript buffer instead of being copied into outbuf.
.with_step:
    lea     rsi, [sep]
    mov     ecx, 4
    rep     movsb
    lea     rsi, [outbuf]
    mov     rdx, rdi
    sub     rdx, rsi
    call    write_all               ; prefix
    mov     rsi, [step_ptr]
    mov     rdx, [step_len]
    call    write_all               ; step
    lea     rsi, [newline]
    mov     edx, 1
    call    write_all               ; "\n"
    ; fall through

; =============================================================================
; exit: always status 0, like the C++ main. Reachable from anywhere, so it
; first re-aligns the stack itself.
; =============================================================================
exit:
    and     rsp, -16                ; rsp multiple of 16
    sub     rsp, 32                 ; shadow space
    xor     ecx, ecx                ; exit code 0
    call    [rel __imp_ExitProcess] ; does not return

; =============================================================================
; parse_marker
;   In:  rdi = index of "[ongoings " in the transcript, rbx = end of line
;   Out: eax = 1 and done/total/step_ptr/step_len filled in, or eax = 0
;   Mirrors parse_marker() in the C++: digits '/' digits ']' spaces step.
;   Clobbers rax, rcx, rdx, rsi, rdi.
; =============================================================================
parse_marker:
    lea     rsi, [rdi + tag_len]    ; rsi = i, just after the tag

    ; ---- N: one or more digits ----------------------------------------------
    mov     rdi, rsi                ; remember where the digits start
    xor     eax, eax                ; value
.n_digit:
    cmp     rsi, rbx
    jae     .n_end
    movzx   edx, byte [r14 + rsi]
    sub     edx, '0'
    cmp     edx, 9                  ; unsigned: catches below '0' too
    ja      .n_end
    imul    eax, eax, 10            ; v = v * 10 + digit, 32-bit wrap
    add     eax, edx
    inc     rsi
    jmp     .n_digit
.n_end:
    cmp     rsi, rdi                ; no digits?
    je      .fail
    mov     [done], eax

    ; ---- '/' --------------------------------------------------------------------
    cmp     rsi, rbx
    jae     .fail
    cmp     byte [r14 + rsi], '/'
    jne     .fail
    inc     rsi

    ; ---- M: one or more digits, and M > 0 ---------------------------------------
    mov     rdi, rsi
    xor     eax, eax
.m_digit:
    cmp     rsi, rbx
    jae     .m_end
    movzx   edx, byte [r14 + rsi]
    sub     edx, '0'
    cmp     edx, 9
    ja      .m_end
    imul    eax, eax, 10
    add     eax, edx
    inc     rsi
    jmp     .m_digit
.m_end:
    cmp     rsi, rdi
    je      .fail
    test    eax, eax                ; total <= 0 (signed) is rejected
    jle     .fail
    mov     [total], eax

    ; ---- ']' ----------------------------------------------------------------------
    cmp     rsi, rbx
    jae     .fail
    cmp     byte [r14 + rsi], ']'
    jne     .fail
    inc     rsi

    ; ---- skip spaces ----------------------------------------------------------------
.skip_sp:
    cmp     rsi, rbx
    jae     .step_start
    cmp     byte [r14 + rsi], ' '
    jne     .step_start
    inc     rsi
    jmp     .skip_sp

    ; ---- step: up to a '"', a backslash followed by 'n', or the line end -------
.step_start:
    lea     rax, [r14 + rsi]
    mov     [step_ptr], rax
    mov     rdi, rsi                ; remember the start
.step:
    cmp     rsi, rbx
    jae     .step_end
    movzx   eax, byte [r14 + rsi]
    cmp     al, '"'
    je      .step_end
    cmp     al, '\'
    jne     .step_next
    lea     rcx, [rsi + 1]          ; backslash: is the next byte an 'n'?
    cmp     rcx, rbx
    jae     .step_next              ;   no next byte: keep the backslash
    cmp     byte [r14 + rcx], 'n'
    je      .step_end               ;   "\n" escape ends the step
.step_next:
    inc     rsi
    jmp     .step
.step_end:
    sub     rsi, rdi
    mov     [step_len], rsi

    ; ---- clamp: done > total becomes total ---------------------------------------
    mov     eax, [done]
    cmp     eax, [total]
    jle     .ok
    mov     eax, [total]
    mov     [done], eax
.ok:
    mov     eax, 1
    ret
.fail:
    xor     eax, eax
    ret

; =============================================================================
; find: naive substring search.
;   In:  rdi = haystack, rsi = end index (search stops there), rdx = start
;        index, rcx = needle, r8 = needle length (> 0)
;   Out: rax = index of the first match at or after rdx, or -1
;   Preserves rdi, rsi, rcx, r8. Clobbers rax, rdx, r9, r11.
; =============================================================================
find:
    mov     rax, rsi
    sub     rax, r8                 ; last index a match could start at
    jb      .none                   ; haystack shorter than needle
.outer:
    cmp     rdx, rax
    ja      .none
    xor     r9, r9                  ; r9 = offset into needle
.inner:
    lea     r11, [rdx + r9]         ; compare haystack[rdx + r9] ...
    movzx   r11d, byte [rdi + r11]
    cmp     r11b, [rcx + r9]        ; ... with needle[r9]
    jne     .advance
    inc     r9
    cmp     r9, r8
    jb      .inner
    mov     rax, rdx                ; whole needle matched
    ret
.advance:
    inc     rdx
    jmp     .outer
.none:
    mov     rax, -1
    ret

; =============================================================================
; find_byte_colon / find_byte_quote: find(':') / find('"') in the stdin
; buffer (r12, length r13) starting at index rdx.
;   Out: rax = index, or -1. Clobbers cl.
; =============================================================================
find_byte_colon:
    mov     cl, ':'
    jmp     find_byte
find_byte_quote:
    mov     cl, '"'
find_byte:
    mov     rax, rdx
.loop:
    cmp     rax, r13
    jae     .none
    cmp     [r12 + rax], cl
    je      .found
    inc     rax
    jmp     .loop
.found:
    ret
.none:
    mov     rax, -1
    ret

; =============================================================================
; put_int: write eax as a signed decimal number at rdi; advance rdi.
;   Clobbers rax, rcx, rdx, rsi, r11. Uses 24 bytes of stack.
; =============================================================================
put_int:
    sub     rsp, 24                 ; scratch: up to 10 digits at rsp+6..15
    test    eax, eax
    jns     .positive
    mov     byte [rdi], '-'
    inc     rdi
    neg     eax                     ; as unsigned this is right even for
                                    ; INT_MIN (0x80000000 -> 2147483648)
.positive:
    ; Produce digits backwards into the scratch area, then copy them forwards.
    lea     r11, [rsp + 16]         ; r11 = end of the digits
    mov     rsi, r11                ; rsi = where the next digit goes, +1
    mov     ecx, 10
.digit:
    xor     edx, edx
    div     ecx                     ; eax = eax / 10, edx = remainder
    add     dl, '0'
    dec     rsi
    mov     [rsi], dl
    test    eax, eax
    jnz     .digit
.copy:
    cmp     rsi, r11                ; rsi -> most significant digit first
    jae     .copied
    mov     al, [rsi]
    mov     [rdi], al
    inc     rdi
    inc     rsi
    jmp     .copy
.copied:
    add     rsp, 24
    ret

; =============================================================================
; write_all: write rdx bytes from rsi to stdout, retrying short writes.
;   Preserves rbx, rsi, rdi (and everything else the Win64 ABI preserves).
; =============================================================================
write_all:
    push    rbx
    push    rsi
    push    rdi                     ; 3 pushes + return address = 32 bytes,
    sub     rsp, 48                 ; so this keeps rsp a multiple of 16:
                                    ; [rsp+32] = 5th arg, [rsp+40] = count
    mov     rdi, rsi                ; rdi = next byte to write
    mov     rbx, rdx                ; rbx = bytes left
    mov     ecx, STD_OUTPUT_HANDLE
    call    [rel __imp_GetStdHandle]
    mov     rsi, rax                ; rsi = stdout handle
.loop:
    test    rbx, rbx
    jz      .done
    ; WriteFile(handle, buf, min(left, MAX_IO), &written, NULL)
    mov     rcx, rsi
    mov     rdx, rdi
    mov     r8, rbx
    mov     eax, MAX_IO
    cmp     r8, rax
    cmova   r8, rax
    lea     r9, [rsp + 40]
    mov     qword [rsp + 40], 0
    mov     qword [rsp + 32], 0     ; no OVERLAPPED
    call    [rel __imp_WriteFile]
    test    eax, eax
    jz      .done                   ; error: give up quietly
    mov     eax, [rsp + 40]         ; bytes written (zero-extends into rax)
    test    eax, eax
    jz      .done
    add     rdi, rax
    sub     rbx, rax
    jmp     .loop
.done:
    add     rsp, 48
    pop     rdi
    pop     rsi
    pop     rbx
    ret

; =============================================================================
; read_all: read a handle to EOF into a growing heap buffer.
;   In:  rcx = handle
;   Out: rax = buffer, rdx = bytes read
;   The buffer starts at 64 KiB and doubles with HeapReAlloc whenever it
;   fills. A read error (including a closed pipe) counts as end of file.
;   If memory runs out, exit quietly.
; =============================================================================
read_all:
    push    rbx
    push    rsi
    push    rdi
    push    rbp
    push    r12                     ; 5 pushes + return address = 48 bytes,
    sub     rsp, 48                 ; so rsp stays a multiple of 16:
                                    ; [rsp+32] = 5th arg, [rsp+40] = count
    mov     r12, rcx                ; r12 = handle

    ; ---- buffer = HeapAlloc(GetProcessHeap(), 0, INITIAL_CAP) --------------------
    call    [rel __imp_GetProcessHeap]
    mov     rdi, rax                ; rdi = heap
    mov     rcx, rax
    xor     edx, edx
    mov     r8d, INITIAL_CAP
    call    [rel __imp_HeapAlloc]
    test    rax, rax
    jz      exit
    mov     rbx, rax                ; rbx = buffer
    mov     esi, INITIAL_CAP        ; rsi = capacity
    xor     ebp, ebp                ; rbp = length so far

.read:
    ; ---- grow when full: HeapReAlloc(heap, 0, buf, cap * 2) ----------------------
    cmp     rbp, rsi
    jb      .space
    mov     rcx, rdi
    xor     edx, edx
    mov     r8, rbx
    lea     r9, [rsi * 2]
    call    [rel __imp_HeapReAlloc]
    test    rax, rax
    jz      exit
    mov     rbx, rax
    shl     rsi, 1

.space:
    ; ---- ReadFile(handle, buf + len, min(cap - len, MAX_IO), &got, NULL) ---------
    mov     rcx, r12
    lea     rdx, [rbx + rbp]
    mov     r8, rsi
    sub     r8, rbp
    mov     eax, MAX_IO
    cmp     r8, rax
    cmova   r8, rax
    lea     r9, [rsp + 40]
    mov     qword [rsp + 40], 0
    mov     qword [rsp + 32], 0     ; no OVERLAPPED
    call    [rel __imp_ReadFile]
    test    eax, eax
    jz      .eof                    ; failure (e.g. broken pipe) = EOF
    mov     eax, [rsp + 40]         ; bytes read (zero-extends into rax)
    test    eax, eax
    jz      .eof                    ; 0 bytes = EOF
    add     rbp, rax
    jmp     .read

.eof:
    mov     rax, rbx
    mov     rdx, rbp
    add     rsp, 48
    pop     r12
    pop     rbp
    pop     rdi
    pop     rsi
    pop     rbx
    ret
