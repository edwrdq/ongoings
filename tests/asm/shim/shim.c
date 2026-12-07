// =============================================================================
// Test shim: runs the macOS ARM64 and Windows ARM64 ports on Linux ARM64.
//
// Those two ports can't run here (no Mac, no Windows on ARM). Their parsing
// code is the same as the Linux ARM64 port, but the OS layer differs: how
// they call open/read/write (macOS) or kernel32 (Windows), which registers
// they rely on surviving a call, and so on.
//
// run_tests.sh rebuilds each of them as a Linux ELF (only the section names
// and the Mach-O @PAGE address syntax are changed) and links it with this
// file plus shim_stubs.s. The functions here stand in for libSystem and
// kernel32, built on Linux syscalls, and they check how they are called:
// wrong arguments make the program exit with status 99, which fails the
// test. shim_stubs.s adds the ABI checks (stack alignment, x18, scrambled
// caller-saved registers).
//
// What this does NOT test: the real Mach-O / PE loaders, real libSystem and
// kernel32 behaviour, and real UTF-8 -> UTF-16 conversion. See the README.
//
// Freestanding: no libc. Built with clang --target=aarch64-linux-gnu.
// =============================================================================
typedef unsigned long u64;
typedef long i64;
typedef unsigned short u16;

// ---- raw Linux syscall -------------------------------------------------------
static i64 sys(i64 n, i64 a, i64 b, i64 c, i64 d, i64 e, i64 f) {
    register i64 x8 __asm__("x8") = n;
    register i64 x0 __asm__("x0") = a;
    register i64 x1 __asm__("x1") = b;
    register i64 x2 __asm__("x2") = c;
    register i64 x3 __asm__("x3") = d;
    register i64 x4 __asm__("x4") = e;
    register i64 x5 __asm__("x5") = f;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5) : "memory");
    return x0;
}
enum { SYS_openat = 56, SYS_read = 63, SYS_write = 64, SYS_exit_group = 94,
       SYS_munmap = 215, SYS_mmap = 222 };

__attribute__((noreturn)) void shim_die(int code) {
    sys(SYS_exit_group, code, 0, 0, 0, 0, 0);
    __builtin_unreachable();
}
#define CHECK(cond) do { if (!(cond)) shim_die(99); } while (0)

// ---- memory: each block is its own mmap, size kept in a 16-byte header -------
static void *block_alloc(u64 n) {
    i64 p = sys(SYS_mmap, 0, (i64)(n + 16), 3, 0x22, -1, 0);
    if (p < 0 && p > -4096) return 0;
    *(u64 *)p = n + 16;
    return (char *)p + 16;
}
static void block_free(void *p) {
    char *base = (char *)p - 16;
    sys(SYS_munmap, (i64)base, (i64)*(u64 *)base, 0, 0, 0, 0);
}
static void *block_realloc(void *p, u64 n) {
    char *q = block_alloc(n);
    if (!q) return 0;
    u64 old = *(u64 *)((char *)p - 16) - 16;
    for (u64 i = 0; i < old && i < n; i++) q[i] = ((char *)p)[i];
    block_free(p);
    return q;
}

// =============================================================================
// libSystem stand-ins (called through shim_stubs.s as _open, _read, ...)
// =============================================================================
int mac_open(const char *path, int flags) {
    CHECK(flags == 0);                              // O_RDONLY
    i64 r = sys(SYS_openat, -100, (i64)path, 0, 0, 0, 0);
    return r < 0 ? -1 : (int)r;
}
i64 mac_read(int fd, void *buf, u64 n) {
    CHECK(n > 0);
    i64 r = sys(SYS_read, fd, (i64)buf, (i64)n, 0, 0, 0);
    return r < 0 ? -1 : r;
}
i64 mac_write(int fd, const void *buf, u64 n) {
    CHECK(fd == 1 && n > 0);
    i64 r = sys(SYS_write, fd, (i64)buf, (i64)n, 0, 0, 0);
    return r < 0 ? -1 : r;
}
void *mac_malloc(u64 n) { CHECK(n > 0); return block_alloc(n); }
void *mac_realloc(void *p, u64 n) { CHECK(p != 0 && n > 0); return block_realloc(p, n); }
void mac_exit(int code) { shim_die(code); }

// =============================================================================
// kernel32 stand-ins. Handles are Linux fds; the heap handle is a sentinel.
// =============================================================================
#define FAKE_HEAP ((void *)0x4ea9)

void *win_GetStdHandle(int which) {
    CHECK(which == -10 || which == -11);
    return (void *)(i64)(which == -10 ? 0 : 1);
}
int win_ReadFile(void *h, void *buf, unsigned n, unsigned *got, void *ov) {
    CHECK(n > 0 && got != 0 && ov == 0);
    i64 r = sys(SYS_read, (i64)h, (i64)buf, n, 0, 0, 0);
    if (r < 0) { *got = 0; return 0; }
    *got = (unsigned)r;
    return 1;
}
int win_WriteFile(void *h, const void *buf, unsigned n, unsigned *put, void *ov) {
    CHECK((i64)h == 1 && n > 0 && put != 0 && ov == 0);
    i64 r = sys(SYS_write, 1, (i64)buf, n, 0, 0, 0);
    if (r < 0) { *put = 0; return 0; }
    *put = (unsigned)r;
    return 1;
}
// Byte-per-unit "conversion": enough to check the measure-then-convert
// protocol and the sizes, since the test paths are ASCII.
int win_MultiByteToWideChar(unsigned cp, unsigned flags, const char *s, int len,
                            u16 *out, int outlen) {
    CHECK(cp == 65001 && flags == 0 && len == -1);
    int n = 0;
    while (s[n]) n++;
    n++;                                            // count the terminator
    if (outlen == 0) { CHECK(out == 0); return n; }
    CHECK(out != 0 && outlen >= n);
    for (int i = 0; i < n; i++) out[i] = (unsigned char)s[i];
    return n;
}
void *win_GetProcessHeap(void) { return FAKE_HEAP; }
void *win_HeapAlloc(void *heap, unsigned flags, u64 n) {
    CHECK(heap == FAKE_HEAP && flags == 0 && n > 0);
    return block_alloc(n);
}
void *win_HeapReAlloc(void *heap, unsigned flags, void *p, u64 n) {
    CHECK(heap == FAKE_HEAP && flags == 0 && p != 0 && n > 0);
    return block_realloc(p, n);
}
void *win_CreateFileW(const u16 *name, unsigned access, unsigned share, void *sa,
                      unsigned disposition, unsigned attrs, void *tmpl) {
    CHECK(access == 0x80000000u && (share & 3) == 3 && sa == 0 &&
          disposition == 3 && tmpl == 0);
    (void)attrs;
    char path[4096];
    int i = 0;
    for (; name[i] && i < 4095; i++) path[i] = (char)name[i];
    path[i] = 0;
    i64 r = sys(SYS_openat, -100, (i64)path, 0, 0, 0, 0);
    return r < 0 ? (void *)-1 : (void *)r;
}
void win_ExitProcess(unsigned code) { shim_die((int)code); }
