#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

#include <stdint.h>
#include <stdio.h>

#include "host_crash.h"

/* ------------------------------------------------------------------------- */
/* Crash report                                                              */
/* ------------------------------------------------------------------------- */

/* The windowed player crashed silently a few times with no debugger
 * attached. The platform handler writes the signal or exception, the raw
 * stack and the last frame index to a fixed temp file (and to the open --log)
 * so a bare run can be diagnosed afterwards. */

#if defined(_WIN32)

static volatile long s_crash_frame = -1;
static const char *s_crash_log_path;

void host_crash_note_frame(long frame)
{
    s_crash_frame = frame;
}

typedef USHORT (WINAPI *capture_backtrace_fn)(ULONG skip, ULONG count, void **trace,
                                              ULONG *hash);
typedef BOOL (WINAPI *sym_init_fn)(void *process, const char *path, BOOL invade);
typedef BOOL (WINAPI *sym_from_addr_fn)(void *process, unsigned long long addr,
                                        unsigned long long *displacement, void *symbol);

/* Mirrors dbghelp's SYMBOL_INFO header (name follows the struct). */
typedef struct {
    unsigned long size_of_struct;
    unsigned long type_index;
    unsigned long long reserved[2];
    unsigned long index;
    unsigned long size;
    unsigned long long mod_base;
    unsigned long flags;
    unsigned long long name_addr;
    char name[1];
} sym_info_min;

static void crash_append(FILE *out, EXCEPTION_POINTERS *ep)
{
    ULONG64 address = (ULONG64)ep->ExceptionRecord->ExceptionAddress;
    fprintf(out, "exception 0x%08lX at 0x%016llX (last frame %ld)\n",
            (unsigned long)ep->ExceptionRecord->ExceptionCode,
            (unsigned long long)address, s_crash_frame);
    if (ep->ExceptionRecord->ExceptionCode == 0xC0000005 &&
        ep->ExceptionRecord->NumberParameters >= 2) {
        fprintf(out, "access %s at 0x%016llX\n",
                ep->ExceptionRecord->ExceptionInformation[0] == 0 ? "read"
                : ep->ExceptionRecord->ExceptionInformation[0] == 1 ? "write" : "?",
                (unsigned long long)ep->ExceptionRecord->ExceptionInformation[1]);
    }
    HMODULE module = NULL;
    GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                           GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                       (const char *)address, &module);
    if (module != NULL) {
        char mod_name[512] = {0};
        GetModuleFileNameA(module, mod_name, (DWORD)sizeof(mod_name));
        fprintf(out, "module 0x%016llX %s\n", (unsigned long long)(uintptr_t)module,
                mod_name);
    }
    void *trace[32] = {0};
    USHORT count = 0;
    HMODULE ntdll = GetModuleHandleA("ntdll.dll");
    capture_backtrace_fn backtrace = ntdll != NULL
        ? (capture_backtrace_fn)(void *)GetProcAddress(ntdll, "RtlCaptureStackBackTrace")
        : NULL;
    if (backtrace != NULL) {
        count = backtrace(0, 32, trace, NULL);
    }
    HMODULE dbghelp = LoadLibraryA("dbghelp.dll");
    sym_from_addr_fn sym_from_addr = NULL;
    void *process = GetCurrentProcess();
    if (dbghelp != NULL) {
        sym_init_fn sym_init =
            (sym_init_fn)(void *)GetProcAddress(dbghelp, "SymInitialize");
        sym_from_addr =
            (sym_from_addr_fn)(void *)GetProcAddress(dbghelp, "SymFromAddr");
        if (sym_init != NULL) {
            sym_init(process, NULL, TRUE);
        }
    }
    for (USHORT i = 0; i < count; i++) {
        fprintf(out, "  #%u 0x%016llX", (unsigned)i, (unsigned long long)(uintptr_t)trace[i]);
        if (sym_from_addr != NULL) {
            char buffer[sizeof(sym_info_min) + 256] = {0};
            sym_info_min *sym = (sym_info_min *)buffer;
            sym->size_of_struct = sizeof(sym_info_min) + 255;
            unsigned long long displacement = 0;
            if (sym_from_addr(process, (unsigned long long)(uintptr_t)trace[i],
                              &displacement, sym) &&
                sym->name_addr != 0) {
                fprintf(out, "  %s+0x%llx", (const char *)(uintptr_t)sym->name_addr,
                        (unsigned long long)displacement);
            }
        }
        fputc('\n', out);
    }
    fflush(out);
}

static LONG WINAPI crash_filter(EXCEPTION_POINTERS *ep)
{
    FILE *report = NULL;
    char path[1200];
    char temp[1024];
    UINT written = GetTempPathA(sizeof(temp), temp);
    if (written > 0 && written < sizeof(temp) - 32) {
        snprintf(path, sizeof(path), "%ss2l-crash-last.txt", temp);
        report = fopen(path, "w");
    }
    if (report == NULL) {
        report = stderr;
    }
    crash_append(report, ep);
    if (report != stderr) {
        fclose(report);
    }
    if (s_crash_log_path != NULL) {
        FILE *log = fopen(s_crash_log_path, "a");
        if (log != NULL) {
            crash_append(log, ep);
            fclose(log);
        }
    }
    return EXCEPTION_EXECUTE_HANDLER;
}

void host_crash_install(void)
{
    SetUnhandledExceptionFilter(crash_filter);
}

void host_crash_set_log_path(const char *path)
{
    s_crash_log_path = path;
}

#else /* POSIX */

#include <execinfo.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "host_posix.h"

static volatile sig_atomic_t s_crash_frame = -1;
static const char *s_crash_log_path;

void host_crash_note_frame(long frame)
{
    s_crash_frame = (sig_atomic_t)frame;
}

static void write_all(int fd, const char *text, size_t len)
{
    while (len > 0) {
        ssize_t wrote = write(fd, text, len);
        if (wrote <= 0) {
            return;
        }
        text += wrote;
        len -= (size_t)wrote;
    }
}

static size_t format_report(char *out, size_t cap, int sig, siginfo_t *info)
{
    size_t used = 0;
    int n = snprintf(out, cap, "signal %d at %p (last frame %ld)\n", sig,
                     info != NULL ? info->si_addr : NULL, (long)s_crash_frame);
    if (n > 0) {
        used = (size_t)n < cap ? (size_t)n : cap - 1;
    }
    void *trace[32];
    int count = backtrace(trace, 32);
    for (int i = 0; i < count && used + 32 < cap; i++) {
        n = snprintf(out + used, cap - used, "  #%d %p\n", i, trace[i]);
        if (n <= 0) {
            break;
        }
        used += (size_t)n < cap - used ? (size_t)n : cap - used - 1;
    }
    return used;
}

static void crash_handler(int sig, siginfo_t *info, void *context)
{
    (void)context;
    char report[4096];
    size_t len = format_report(report, sizeof(report), sig, info);
    char path[1200];
    const char *temp = host_tmp_dir();
    snprintf(path, sizeof(path), "%ss2l-crash-last.txt", temp);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) {
        write_all(fd, report, len);
        close(fd);
    }
    if (s_crash_log_path != NULL) {
        int log = open(s_crash_log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (log >= 0) {
            write_all(log, report, len);
            close(log);
        }
    }
    _exit(128 + sig);
}

void host_crash_install(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = crash_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGFPE, &sa, NULL);
    sigaction(SIGABRT, &sa, NULL);
}

void host_crash_set_log_path(const char *path)
{
    s_crash_log_path = path;
}

#endif
