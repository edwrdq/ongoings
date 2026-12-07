// =============================================================================
// Entry points and ABI checks for the shim (see shim.c).
//
// Every stand-in function goes through a stub that:
//   - checks sp is a multiple of 16 at the call (exit 98 if not),
//   - checks x18 still holds the value _start put there (exit 97 if not):
//     both macOS and Windows reserve x18, so the ports must not touch it,
//   - calls the C function,
//   - then overwrites every caller-saved register except x0 (the result)
//     with garbage, so code that wrongly expects one to survive a call
//     breaks in the test instead of on a real machine.
// =============================================================================
    .equ X18_MAGIC, 0x181

    .text
    .global _start
_start:
    mov     x18, #X18_MAGIC         // the ports must leave this alone
    mov     x29, #0
    mov     x30, #0
#ifdef SHIM_WINDOWS
    bl      start                   // Windows port's entry
#else
    bl      _main                   // macOS port's entry
#endif
    mov     x0, #96                 // the ports must never return
    bl      shim_die

.macro STUB name, impl
    .global \name
\name:
    mov     x16, sp
    tst     x16, #15
    b.ne    1f
    cmp     x18, #X18_MAGIC
    b.ne    2f
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    bl      \impl
    ldp     x29, x30, [sp], #16
    mov     x1,  #0xbad1
    mov     x2,  #0xbad2
    mov     x3,  #0xbad3
    mov     x4,  #0xbad4
    mov     x5,  #0xbad5
    mov     x6,  #0xbad6
    mov     x7,  #0xbad7
    mov     x8,  #0xbad8
    mov     x9,  #0xbad9
    mov     x10, #0xbada
    mov     x11, #0xbadb
    mov     x12, #0xbadc
    mov     x13, #0xbadd
    mov     x14, #0xbade
    mov     x15, #0xbadf
    mov     x16, #0xbae0
    mov     x17, #0xbae1
    ret
1:  mov     x0, #98
    bl      shim_die
2:  mov     x0, #97
    bl      shim_die
.endm

#ifdef SHIM_WINDOWS
    STUB    stub_GetStdHandle,        win_GetStdHandle
    STUB    stub_ReadFile,            win_ReadFile
    STUB    stub_WriteFile,           win_WriteFile
    STUB    stub_CreateFileW,         win_CreateFileW
    STUB    stub_MultiByteToWideChar, win_MultiByteToWideChar
    STUB    stub_GetProcessHeap,      win_GetProcessHeap
    STUB    stub_HeapAlloc,           win_HeapAlloc
    STUB    stub_HeapReAlloc,         win_HeapReAlloc
    STUB    stub_ExitProcess,         win_ExitProcess

    // The import table: __imp_X holds the address of X, as the Windows
    // loader would fill it in.
    .data
    .balign 8
    .global __imp_GetStdHandle, __imp_ReadFile, __imp_WriteFile
    .global __imp_CreateFileW, __imp_MultiByteToWideChar, __imp_GetProcessHeap
    .global __imp_HeapAlloc, __imp_HeapReAlloc, __imp_ExitProcess
__imp_GetStdHandle:        .quad stub_GetStdHandle
__imp_ReadFile:            .quad stub_ReadFile
__imp_WriteFile:           .quad stub_WriteFile
__imp_CreateFileW:         .quad stub_CreateFileW
__imp_MultiByteToWideChar: .quad stub_MultiByteToWideChar
__imp_GetProcessHeap:      .quad stub_GetProcessHeap
__imp_HeapAlloc:           .quad stub_HeapAlloc
__imp_HeapReAlloc:         .quad stub_HeapReAlloc
__imp_ExitProcess:         .quad stub_ExitProcess
#else
    STUB    _open,    mac_open
    STUB    _read,    mac_read
    STUB    _write,   mac_write
    STUB    _malloc,  mac_malloc
    STUB    _realloc, mac_realloc
    STUB    _exit,    mac_exit
#endif
