// Portable low-level process, signal, scheduling, and hardware-probe shim for ffmpeg-blood.
// Compiled and linked directly into the Blood binary via package.blood Ffi.

#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <time.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <process.h>
#else
#include <fcntl.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

#if defined(__APPLE__)
#include <sys/sysctl.h>
#endif

// Platform identifiers matching Blood enum constants.
int32_t fb_platform_id(void) {
#if defined(__APPLE__)
    return 1; // macOS
#elif defined(__linux__)
    return 2; // Linux
#elif defined(_WIN32)
    return 3; // Windows
#else
    return 0; // Other
#endif
}

int32_t fb_is_arm64(void) {
#if defined(__aarch64__) || defined(_M_ARM64)
    return 1;
#else
    return 0;
#endif
}

// Fast (<50 us) local hardware-acceleration backend probe:
// 0 = Software, 1 = VideoToolbox (Apple Silicon / macOS), 2 = NVENC (CUDA), 3 = VAAPI
int32_t fb_detect_gpu_backend(void) {
#if defined(__APPLE__)
    return 1;
#elif defined(__linux__)
    struct stat st;
    if (stat("/dev/nvidia0", &st) == 0 || stat("/dev/nvidiactl", &st) == 0) {
        return 2;
    }
    if (stat("/dev/dri/renderD128", &st) == 0) {
        return 3;
    }
    return 0;
#elif defined(_WIN32)
    HMODULE nv = LoadLibraryA("nvEncodeAPI64.dll");
    if (nv != NULL) {
        FreeLibrary(nv);
        return 2;
    }
    HMODULE cuda = LoadLibraryA("nvcuda.dll");
    if (cuda != NULL) {
        FreeLibrary(cuda);
        return 2;
    }
    return 0;
#else
    return 0;
#endif
}

#if defined(__APPLE__)
static int fb_sysctl_u64(const char *name, uint64_t *out) {
    uint64_t val = 0;
    size_t len = sizeof(val);
    if (sysctlbyname(name, &val, &len, NULL, 0) != 0) {
        return 0;
    }
    if (len == 4) {
        *out = (uint64_t)(uint32_t)val;
    } else {
        *out = val;
    }
    return 1;
}

static uint64_t fb_popcount64(uint64_t x) {
    return (uint64_t)__builtin_popcountll(x);
}
#endif

uint64_t fb_unix_seconds(void) {
    time_t t = time(NULL);
    return t > 0 ? (uint64_t)t : 0ULL;
}

uint64_t fb_cpu_count(void) {
#if defined(__APPLE__)
    uint64_t n = 0;
    if (fb_sysctl_u64("hw.logicalcpu", &n) && n > 0) {
        return n;
    }
    return 1;
#elif defined(_WIN32)
    SYSTEM_INFO info;
    GetSystemInfo(&info);
    return info.dwNumberOfProcessors > 0 ? (uint64_t)info.dwNumberOfProcessors : 1;
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (uint64_t)n : 1;
#endif
}

// Thermal/battery-aware concurrency scaling on macOS via kern.sched_recommended_cores.
uint64_t fb_adaptive_slots(uint64_t requested) {
    if (requested == 0) requested = 1;
#if defined(__APPLE__)
    uint64_t total = fb_cpu_count();
    uint64_t mask = 0;
    if (!fb_sysctl_u64("kern.sched_recommended_cores", &mask) || mask == 0) {
        return requested;
    }
    uint64_t active = fb_popcount64(mask);
    if (active > total) active = total;
    if (active == 0) active = 1;
    if (active >= total) {
        return requested;
    }
    uint64_t scaled = (requested * active + (total / 2)) / total;
    if (scaled < 1) scaled = 1;
    if (scaled > requested) scaled = requested;
    return scaled;
#else
    return requested;
#endif
}

// Helper: unpack NUL-delimited argv buffer into NULL-terminated char** array.
// Returns allocated array (caller frees array; strings point into buf copy).
static char **fb_unpack_argv(const uint8_t *buf, size_t len, uint64_t argc, char **copy_out) {
    char *copy = (char *)malloc(len + 1);
    if (!copy) return NULL;
    if (len > 0) memcpy(copy, buf, len);
    copy[len] = '\0';

    char **argv = (char **)calloc((size_t)argc + 1, sizeof(char *));
    if (!argv) {
        free(copy);
        return NULL;
    }

    size_t off = 0;
    uint64_t idx = 0;
    while (idx < argc && off <= len) {
        argv[idx] = copy + off;
        size_t slen = strlen(copy + off);
        off += slen + 1;
        idx++;
    }
    argv[idx] = NULL;
    *copy_out = copy;
    return argv;
}

#if !defined(_WIN32)
static volatile sig_atomic_t g_child_pid = 0;

static void fb_forward_signal(int sig) {
    pid_t pid = (pid_t)g_child_pid;
    if (pid > 0) {
        kill(pid, sig);
    } else {
        _exit(128 + sig);
    }
}

void fb_install_signal_forwarders(void) {
    signal(SIGINT, fb_forward_signal);
    signal(SIGTERM, fb_forward_signal);
    signal(SIGHUP, fb_forward_signal);
}
#else
void fb_install_signal_forwarders(void) {}
#endif

#if defined(_WIN32)
static int fb_append_char(char **buf, size_t *len, size_t *cap, char ch) {
    if (*len + 2 > *cap) {
        size_t ncap = (*cap == 0) ? 256 : (*cap * 2);
        char *nb = (char *)realloc(*buf, ncap);
        if (!nb) return -1;
        *buf = nb;
        *cap = ncap;
    }
    (*buf)[(*len)++] = ch;
    (*buf)[*len] = '\0';
    return 0;
}

// Quote one argv token following standard Windows CreateProcessA/CRT parsing rules.
static int fb_append_win_arg(char **buf, size_t *len, size_t *cap, const char *arg) {
    if (*len > 0 && fb_append_char(buf, len, cap, ' ') != 0) return -1;
    int need_quote = (arg[0] == '\0');
    for (const char *p = arg; *p != '\0'; ++p) {
        if (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\v' || *p == '"') {
            need_quote = 1;
            break;
        }
    }
    if (!need_quote) {
        for (const char *p = arg; *p != '\0'; ++p) {
            if (fb_append_char(buf, len, cap, *p) != 0) return -1;
        }
        return 0;
    }
    if (fb_append_char(buf, len, cap, '"') != 0) return -1;
    const char *p = arg;
    while (*p != '\0') {
        size_t bs = 0;
        while (*p == '\\') {
            bs++;
            p++;
        }
        if (*p == '\0') {
            for (size_t i = 0; i < bs * 2; ++i) {
                if (fb_append_char(buf, len, cap, '\\') != 0) return -1;
            }
            break;
        } else if (*p == '"') {
            for (size_t i = 0; i < bs * 2 + 1; ++i) {
                if (fb_append_char(buf, len, cap, '\\') != 0) return -1;
            }
            if (fb_append_char(buf, len, cap, '"') != 0) return -1;
            p++;
        } else {
            for (size_t i = 0; i < bs; ++i) {
                if (fb_append_char(buf, len, cap, '\\') != 0) return -1;
            }
            if (fb_append_char(buf, len, cap, *p) != 0) return -1;
            p++;
        }
    }
    if (fb_append_char(buf, len, cap, '"') != 0) return -1;
    return 0;
}

static char *fb_build_win_cmdline(char **argv, uint64_t argc) {
    char *cmd = NULL;
    size_t len = 0, cap = 0;
    for (uint64_t i = 0; i < argc && argv[i] != NULL; ++i) {
        if (fb_append_win_arg(&cmd, &len, &cap, argv[i]) != 0) {
            free(cmd);
            return NULL;
        }
    }
    if (!cmd) {
        cmd = (char *)calloc(1, 1);
    }
    return cmd;
}

static int32_t fb_win_spawn_wait(
    const char *prog,
    char **argv,
    uint64_t argc,
    int32_t set_held_env,
    int32_t capture_stderr,
    uint8_t *err_buf,
    size_t err_cap,
    uint64_t *err_len_out
) {
    if (err_len_out) *err_len_out = 0;
    char *cmdline = fb_build_win_cmdline(argv, argc);
    if (!cmdline) return 127;

    if (set_held_env) {
        SetEnvironmentVariableA("FFMPEG_BLOOD_HELD", "1");
    }

    HANDLE err_read = NULL;
    HANDLE err_write = NULL;
    SECURITY_ATTRIBUTES sa;
    ZeroMemory(&sa, sizeof(sa));
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;

    STARTUPINFOA si;
    PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof(si));
    ZeroMemory(&pi, sizeof(pi));
    si.cb = sizeof(si);

    if (capture_stderr) {
        if (CreatePipe(&err_read, &err_write, &sa, 0)) {
            SetHandleInformation(err_read, HANDLE_FLAG_INHERIT, 0);
            si.dwFlags = STARTF_USESTDHANDLES;
            si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
            si.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE);
            si.hStdError = err_write;
        } else {
            capture_stderr = 0;
        }
    }

    const char *app = (strchr(prog, '\\') != NULL || strchr(prog, '/') != NULL) ? prog : NULL;
    BOOL ok = CreateProcessA(app, cmdline, NULL, NULL, capture_stderr ? TRUE : FALSE, 0, NULL, NULL, &si, &pi);
    free(cmdline);
    if (err_write) CloseHandle(err_write);
    if (!ok) {
        if (err_read) CloseHandle(err_read);
        fprintf(stderr, "ffmpeg-blood: spawn %s failed (win32=%lu)\n", prog, (unsigned long)GetLastError());
        return 127;
    }
    CloseHandle(pi.hThread);

    size_t captured = 0;
    if (capture_stderr && err_read) {
        uint8_t drain[4096];
        DWORD n = 0;
        while (ReadFile(err_read, drain, sizeof(drain), &n, NULL) && n > 0) {
            size_t un = (size_t)n;
            if (err_buf && captured < err_cap) {
                size_t avail = err_cap - captured;
                size_t take = un < avail ? un : avail;
                memcpy(err_buf + captured, drain, take);
                captured += take;
            }
        }
        CloseHandle(err_read);
    }
    if (err_len_out) *err_len_out = (uint64_t)captured;

    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exit_code = 1;
    GetExitCodeProcess(pi.hProcess, &exit_code);
    CloseHandle(pi.hProcess);
    return (int32_t)exit_code;
}
#endif

// Zero-overhead in-place exec (never returns on success on POSIX; returns exit code on Windows or 127 on error).
int32_t fb_exec_packed(
    const uint8_t *prog_ptr, size_t prog_len,
    const uint8_t *argv_ptr, size_t argv_len,
    uint64_t argc
) {
    char *prog = (char *)malloc(prog_len + 1);
    if (!prog) return 127;
    if (prog_len > 0) memcpy(prog, prog_ptr, prog_len);
    prog[prog_len] = '\0';

    char *copy = NULL;
    char **argv = fb_unpack_argv(argv_ptr, argv_len, argc, &copy);
    if (!argv) {
        free(prog);
        return 127;
    }

#if defined(_WIN32)
    int32_t rc = fb_win_spawn_wait(prog, argv, argc, 0, 0, NULL, 0, NULL);
    free(argv);
    free(copy);
    free(prog);
    return rc;
#else
    execv(prog, argv);
    // Fallback to PATH lookup if not an absolute/relative path with '/'
    if (strchr(prog, '/') == NULL) {
        execvp(prog, argv);
    }
    fprintf(stderr, "ffmpeg-blood: exec %s failed: %s\n", prog, strerror(errno));
    free(argv);
    free(copy);
    free(prog);
    return 127;
#endif
}

// Spawn child with optional nice priority, held-slot env guard, signal forwarding,
// and optional stderr capture (only allocated/piped when capture_stderr != 0).
// Returns child exit code (or 128 + sig, or 127 on spawn error).
int32_t fb_spawn_wait_packed(
    const uint8_t *prog_ptr, size_t prog_len,
    const uint8_t *argv_ptr, size_t argv_len,
    uint64_t argc,
    int32_t apply_nice,
    int32_t nice_val,
    int32_t capture_stderr,
    uint8_t *err_buf, size_t err_cap,
    uint64_t *err_len_out
) {
    if (err_len_out) *err_len_out = 0;

    char *prog = (char *)malloc(prog_len + 1);
    if (!prog) return 127;
    if (prog_len > 0) memcpy(prog, prog_ptr, prog_len);
    prog[prog_len] = '\0';

    char *copy = NULL;
    char **argv = fb_unpack_argv(argv_ptr, argv_len, argc, &copy);
    if (!argv) {
        free(prog);
        return 127;
    }

#if defined(_WIN32)
    int32_t rc = fb_win_spawn_wait(prog, argv, argc, 1, capture_stderr, err_buf, err_cap, err_len_out);
    free(argv);
    free(copy);
    free(prog);
    return rc;
#else
    int err_pipe[2] = {-1, -1};
    if (capture_stderr) {
        if (pipe(err_pipe) != 0) {
            err_pipe[0] = -1;
            err_pipe[1] = -1;
            capture_stderr = 0;
        }
    }

    pid_t pid = fork();
    if (pid < 0) {
        if (capture_stderr) {
            close(err_pipe[0]);
            close(err_pipe[1]);
        }
        fprintf(stderr, "ffmpeg-blood: fork failed: %s\n", strerror(errno));
        free(argv);
        free(copy);
        free(prog);
        return 127;
    }

    if (pid == 0) {
        // Child process
        if (capture_stderr) {
            close(err_pipe[0]);
            dup2(err_pipe[1], STDERR_FILENO);
            close(err_pipe[1]);
        }
        setenv("FFMPEG_BLOOD_HELD", "1", 1);
        if (apply_nice) {
            int clamped = nice_val;
            if (clamped < -20) clamped = -20;
            if (clamped > 20) clamped = 20;
            (void)setpriority(PRIO_PROCESS, 0, clamped);
        }
        execv(prog, argv);
        if (strchr(prog, '/') == NULL) {
            execvp(prog, argv);
        }
        fprintf(stderr, "ffmpeg-blood: exec %s failed: %s\n", prog, strerror(errno));
        _exit(127);
    }

    // Parent process
    g_child_pid = pid;
    size_t captured = 0;

    if (capture_stderr) {
        close(err_pipe[1]);
        uint8_t drain[4096];
        for (;;) {
            ssize_t n = read(err_pipe[0], drain, sizeof(drain));
            if (n > 0) {
                size_t un = (size_t)n;
                if (err_buf && captured < err_cap) {
                    size_t avail = err_cap - captured;
                    size_t take = un < avail ? un : avail;
                    memcpy(err_buf + captured, drain, take);
                    captured += take;
                }
            } else if (n == 0) {
                break;
            } else if (errno == EINTR) {
                continue;
            } else {
                break;
            }
        }
        close(err_pipe[0]);
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            status = 0;
            break;
        }
    }
    g_child_pid = 0;

    if (err_len_out) *err_len_out = (uint64_t)captured;

    free(argv);
    free(copy);
    free(prog);

    if (WIFEXITED(status)) {
        return (int32_t)WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return (int32_t)(128 + WTERMSIG(status));
    }
    return 1;
#endif
}

// Fast binary exists check (regular file and executable on POSIX, exists on Windows).
int32_t fb_is_executable_file(const uint8_t *path_ptr, size_t path_len) {
    char *path = (char *)malloc(path_len + 1);
    if (!path) return 0;
    if (path_len > 0) memcpy(path, path_ptr, path_len);
    path[path_len] = '\0';
#if defined(_WIN32)
    DWORD attr = GetFileAttributesA(path);
    free(path);
    return (attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY)) ? 1 : 0;
#else
    struct stat st;
    int ok = (stat(path, &st) == 0 && S_ISREG(st.st_mode) && access(path, X_OK) == 0) ? 1 : 0;
    free(path);
    return ok;
#endif
}
