/* Terminal mode, viewport and input. The shell owns these on its main thread. */

/* What `oriel_tty_restore` returns: the changes still in effect. The shell
 * names them, so keep `unrestored_names` there in this order. */
enum { changed_input = 1, changed_output = 2, changed_cp = 4, changed_handler = 8 };

/* What `oriel_tty_open` returns: 0 once open, or the step that failed. The
 * shell names them, so keep `openError` there in this order. */
enum { open_not_terminal = 1, open_unrestored, open_wake_failed, open_screen_failed, open_handler_failed, open_mode_failed };
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <string.h>

static HANDLE input, output;
static DWORD input_mode, output_mode;
static UINT output_cp;
static WCHAR high_surrogate;
static volatile LONG console_interrupt;
/* Ends an idle read early. Never closed: a worker may still signal it while
 * the session shuts down. */
static HANDLE volatile wake_event;

static HANDLE wake_handle(void) {
    return InterlockedCompareExchangePointer((PVOID volatile *)&wake_event, NULL, NULL);
}

/* Any thread, at any time: a wake before the wait ends that wait too. */
void oriel_tty_wake(void) {
    const HANDLE event = wake_handle();
    if (event) SetEvent(event);
}

/* A console window can change size without an input record. */
int oriel_tty_size_events(void) { return 0; }

/* Guards the console modes. A close event restores them from its own thread,
 * and the process ends when that handler returns: it must wait for a change
 * or a restore under way here, then undo what is left. Handlers are added and
 * removed outside it, as the system may hold its own lock while calling one. */
static SRWLOCK mode_lock = SRWLOCK_INIT;
static DWORD changed;
/* The process is ending: no mode may change again. */
static int closing;
static int handler_installed;

static BOOL change(DWORD step, BOOL done) {
    if (done) changed |= step;
    return done;
}

/* A step that fails stays in `changed`. The lock is held. */
static void undo_modes(void) {
    if ((changed & changed_input) && SetConsoleMode(input, input_mode)) changed &= ~(DWORD)changed_input;
    if ((changed & changed_cp) && SetConsoleOutputCP(output_cp)) changed &= ~(DWORD)changed_cp;
    if ((changed & changed_output) && SetConsoleMode(output, output_mode)) changed &= ~(DWORD)changed_output;
}

static BOOL WINAPI console_control(DWORD event) {
    /* The system ends the process once this returns, so leave the console
     * as it was. The interrupt path shuts down from the read loop. */
    if (event == CTRL_CLOSE_EVENT || event == CTRL_LOGOFF_EVENT || event == CTRL_SHUTDOWN_EVENT) {
        AcquireSRWLockExclusive(&mode_lock);
        closing = 1;
        undo_modes();
        ReleaseSRWLockExclusive(&mode_lock);
        return FALSE;
    }
    if (event != CTRL_BREAK_EVENT && event != CTRL_C_EVENT) return FALSE;
    InterlockedExchange(&console_interrupt, 1);
    oriel_tty_wake();
    return TRUE;
}

/* Undo what a session or a failed open changed. Returns what could not be
 * undone; a later call tries that again. */
int oriel_tty_restore(void) {
    AcquireSRWLockExclusive(&mode_lock);
    undo_modes();
    int left = (int)changed;
    ReleaseSRWLockExclusive(&mode_lock);
    if (handler_installed && SetConsoleCtrlHandler(console_control, FALSE)) handler_installed = 0;
    if (handler_installed) left |= changed_handler;
    return left;
}

static int open_failed(int step, int *os_error) {
    *os_error = (int)GetLastError();
    return step;
}

int oriel_tty_open(int *os_error) {
    *os_error = 0;
    /* What an earlier session left would be saved as the original state. */
    if (oriel_tty_restore()) return open_unrestored;
    input = GetStdHandle(STD_INPUT_HANDLE);
    output = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!GetConsoleMode(input, &input_mode) || !GetConsoleMode(output, &output_mode))
        return open_failed(open_not_terminal, os_error);
    if (!wake_handle()) {
        const HANDLE event = CreateEventW(NULL, FALSE, FALSE, NULL);
        if (!event) return open_failed(open_wake_failed, os_error);
        InterlockedExchangePointer((PVOID volatile *)&wake_event, event);
    }
    output_cp = GetConsoleOutputCP();
    high_surrogate = 0;
    InterlockedExchange(&console_interrupt, 0);
    if (!SetConsoleCtrlHandler(console_control, TRUE)) return open_failed(open_handler_failed, os_error);
    handler_installed = 1;
    AcquireSRWLockExclusive(&mode_lock);
    const int opened = !closing &&
        change(changed_output, SetConsoleMode(output, output_mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING)) &&
        change(changed_cp, SetConsoleOutputCP(CP_UTF8)) &&
        change(changed_input, SetConsoleMode(input, ENABLE_EXTENDED_FLAGS | ENABLE_WINDOW_INPUT | ENABLE_MOUSE_INPUT));
    const int failed = opened ? 0 : open_failed(open_mode_failed, os_error);
    ReleaseSRWLockExclusive(&mode_lock);
    if (failed) oriel_tty_restore();
    return failed;
}

/* Release what the session holds. The modes are `oriel_tty_restore`'s. */
void oriel_tty_close(void) { high_surrogate = 0; }

/* The exit status that an interrupt asks for, or 0. */
int oriel_tty_signal_status(void) {
    return InterlockedCompareExchange(&console_interrupt, 0, 0) ? 130 : 0;
}

int oriel_tty_size(unsigned short size[2]) {
    CONSOLE_SCREEN_BUFFER_INFO info;
    if (!GetConsoleScreenBufferInfo(output, &info)) return 0;
    size[0] = info.srWindow.Right - info.srWindow.Left + 1;
    size[1] = info.srWindow.Bottom - info.srWindow.Top + 1;
    return 1;
}

static int key_bytes(KEY_EVENT_RECORD key, char bytes[64]) {
    if (!key.bKeyDown) return 0;
    const char *sequence = NULL;
    switch (key.wVirtualKeyCode) {
        case VK_UP: sequence = "\033[A"; break;
        case VK_DOWN: sequence = "\033[B"; break;
        case VK_RIGHT: sequence = "\033[C"; break;
        case VK_LEFT: sequence = "\033[D"; break;
        case VK_PRIOR: sequence = "\033[5~"; break;
        case VK_NEXT: sequence = "\033[6~"; break;
        case VK_HOME: sequence = "\033[H"; break;
        case VK_END: sequence = "\033[F"; break;
        case VK_DELETE: sequence = "\033[3~"; break;
        case VK_TAB:
            if (key.dwControlKeyState & SHIFT_PRESSED) sequence = "\033[Z";
            break;
    }
    if (sequence) {
        high_surrogate = 0;
        const size_t len = strlen(sequence);
        memcpy(bytes, sequence, len);
        return (int)len;
    }
    WCHAR ch = key.uChar.UnicodeChar;
    if (ch >= 0xd800 && ch < 0xdc00) {
        high_surrogate = ch;
        return 0;
    }
    WCHAR pair[] = { high_surrogate, ch };
    int count = high_surrogate && ch >= 0xdc00 && ch < 0xe000 ? 2 : 1;
    high_surrogate = 0;
    return ch ? WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, pair + (2 - count), count, bytes, 64, NULL, NULL) : 0;
}

/* Turns a mouse record into decoder packets (shell.zig). */
extern int oriel_tty_mouse(unsigned buttons, unsigned flags, int col, int row, int cols, int rows, char bytes[64]);

static int mouse_bytes(MOUSE_EVENT_RECORD mouse, char bytes[64]) {
    /* An unknown viewport holds no cell, but a release still counts. */
    CONSOLE_SCREEN_BUFFER_INFO info = {0};
    int cols = 0, rows = 0;
    if (GetConsoleScreenBufferInfo(output, &info)) {
        cols = info.srWindow.Right - info.srWindow.Left + 1;
        rows = info.srWindow.Bottom - info.srWindow.Top + 1;
    }
    return oriel_tty_mouse(mouse.dwButtonState, mouse.dwEventFlags,
                           mouse.dwMousePosition.X - info.srWindow.Left + 1,
                           mouse.dwMousePosition.Y - info.srWindow.Top + 1, cols, rows, bytes);
}

/* 0 means that no input is queued, so records that carry none (a key's
 * release, a resize) are skipped instead of reported. */
int oriel_tty_read(char bytes[64], int timeout_ms) {
    const HANDLE sources[2] = { input, wake_handle() };
    for (;;) {
        if (InterlockedCompareExchange(&console_interrupt, 0, 0)) return -3;
        const DWORD wait = WaitForMultipleObjects(2, sources, FALSE, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
        /* The lowest ready handle is reported, so a wake means no input. */
        if (wait == WAIT_TIMEOUT || wait == WAIT_OBJECT_0 + 1) return 0;
        if (wait != WAIT_OBJECT_0) return -1;
        INPUT_RECORD record;
        DWORD count;
        if (!ReadConsoleInputW(input, &record, 1, &count)) return -1;
        int size = 0;
        if (count && record.EventType == KEY_EVENT) size = key_bytes(record.Event.KeyEvent, bytes);
        if (count && record.EventType == MOUSE_EVENT) size = mouse_bytes(record.Event.MouseEvent, bytes);
        if (size) return size;
        timeout_ms = 0;
    }
}
#else
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static struct termios original;
/* The session's input mode is set and `original` is due back. */
static int mode_changed;
/* The first four end the session; the others only end an idle wait, so the
 * shell reads the terminal's size again. */
static const int signals[] = { SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGWINCH, SIGCONT };
static const unsigned stop_signals = 4;
static int screen_fd = -1;
static struct sigaction previous[sizeof(signals) / sizeof(signals[0])];
static unsigned installed;
/* A process-directed signal can run on a worker while the UI reads this. */
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "terminal signals require lock-free int atomics");
static atomic_int interrupted;
/* Input taken while a stalled write waited. It is served before the
 * descriptor again, so packets and split sequences keep their order. This is
 * a ring whose capacity is a power of two: reading from it moves nothing. */
static unsigned char staged_bytes[4096];
static unsigned char *staged = staged_bytes;
static size_t staged_cap = sizeof(staged_bytes);
static size_t staged_head;
static size_t staged_len;
/* Input beyond this stays in the kernel until the shell has read some. */
static const size_t staged_limit = 1 << 20;
/* How much staged input has already been searched for a quit. */
static size_t searched;
/* The input ended while a stalled write waited. */
static int input_closed;
/* A pipe that ends an idle read early. Workers and signal handlers can use it
 * while the session shuts down, so it lives as long as the process: closing it
 * could send their byte to a reused descriptor. */
static int wake_reader = -1;
static atomic_int wake_writer = -1;

/* Any thread or signal handler, at any time: a wake before the wait ends that
 * wait too. A full pipe already does. */
void oriel_tty_wake(void) {
    const int fd = atomic_load(&wake_writer);
    if (fd < 0) return;
    const int saved = errno;
    while (write(fd, "", 1) < 0 && errno == EINTR) {}
    errno = saved;
}

static void drain_wakes(void) {
    char bytes[64];
    ssize_t count;
    do count = read(wake_reader, bytes, sizeof(bytes));
    while (count == (ssize_t)sizeof(bytes) || (count < 0 && errno == EINTR));
}

static int open_wake(void) {
    if (wake_reader >= 0) return 1;
    int fds[2];
    if (pipe(fds) != 0) return 0;
    for (int at = 0; at < 2; ++at) {
        const int flags = fcntl(fds[at], F_GETFL);
        if (flags < 0 || fcntl(fds[at], F_SETFL, flags | O_NONBLOCK) != 0 ||
            fcntl(fds[at], F_SETFD, FD_CLOEXEC) != 0) {
            close(fds[0]);
            close(fds[1]);
            return 0;
        }
    }
    wake_reader = fds[0];
    atomic_store(&wake_writer, fds[1]);
    return 1;
}

static void stop(int sig) {
    atomic_store(&interrupted, sig);
    oriel_tty_wake();
}

static void look_again(int sig) {
    (void)sig;
    oriel_tty_wake();
}

static int interrupted_signal(void) { return atomic_load(&interrupted); }

/* SIGWINCH goes only to the terminal's own session. */
int oriel_tty_size_events(void) { return tcgetpgrp(STDOUT_FILENO) >= 0; }

static int restore_signals(void) {
    while (installed) {
        const unsigned at = installed - 1;
        if ((at >= stop_signals || previous[at].sa_handler != SIG_IGN) &&
            sigaction(signals[at], &previous[at], NULL) != 0)
            return 0;
        installed = at;
    }
    return 1;
}

static int set_mode(const struct termios *mode) {
    int result;
    do result = tcsetattr(STDIN_FILENO, TCSANOW, mode);
    while (result != 0 && errno == EINTR);
    return result == 0;
}

/* Undo what a session or a failed open changed, but keep the screen
 * writable to report it. Returns what could not be undone; a later call
 * tries that again. */
int oriel_tty_restore(void) {
    int left = 0;
    if (mode_changed) {
        /* The resumed shell must not receive terminal mouse packets or other
         * raw input left over from the session. Do not drain output here. */
        while (tcflush(STDIN_FILENO, TCIFLUSH) != 0 && errno == EINTR) {}
        if (set_mode(&original)) mode_changed = 0;
        else left |= changed_input;
    }
    if (!restore_signals()) left |= changed_handler;
    return left;
}

/* Open a separate file description so nonblocking writes do not change
 * the shell's flags on its inherited stdout. */
static int open_terminal_output(int output_fd) {
    char name[1024];
    const int unnamed = ttyname_r(output_fd, name, sizeof(name));
    if (unnamed) {
        errno = unnamed;
        return -1;
    }
    int fd = open(name, O_WRONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat original_fd, new_fd;
    if (fstat(output_fd, &original_fd) == 0 && fstat(fd, &new_fd) == 0 &&
        original_fd.st_dev == new_fd.st_dev && original_fd.st_ino == new_fd.st_ino)
        return fd;
    close(fd);
    errno = ENXIO;
    return -1;
}

static void reset_staging(void) {
    if (staged != staged_bytes) munmap(staged, staged_cap);
    staged = staged_bytes;
    staged_cap = sizeof(staged_bytes);
    staged_head = 0;
    staged_len = 0;
    searched = 0;
}

/* Release what the session holds. The mode and the signals are
 * `oriel_tty_restore`'s, so that its last result is the one reported. */
void oriel_tty_close(void) {
    reset_staging();
    if (screen_fd >= 0) close(screen_fd);
    screen_fd = -1;
}

/* Undoes a partial open, after noting why it failed. */
static int open_failed(int step, int *os_error) {
    *os_error = errno;
    oriel_tty_restore();
    oriel_tty_close();
    return step;
}

int oriel_tty_open(int *os_error) {
    *os_error = 0;
    /* What an earlier session left would be saved as the original state. */
    if (oriel_tty_restore()) return open_unrestored;
    if (!isatty(STDOUT_FILENO) || tcgetattr(STDIN_FILENO, &original) != 0) return open_failed(open_not_terminal, os_error);
    if (!open_wake()) return open_failed(open_wake_failed, os_error);
    screen_fd = open_terminal_output(STDOUT_FILENO);
    if (screen_fd < 0) return open_failed(open_screen_failed, os_error);
    atomic_store(&interrupted, 0);
    input_closed = 0;
    struct sigaction action = {0};
    sigemptyset(&action.sa_mask);
    for (; installed < sizeof(signals) / sizeof(signals[0]); ++installed) {
        const int stops = installed < stop_signals;
        action.sa_handler = stops ? stop : look_again;
        /* A resize must not fail the app's own system calls. */
        action.sa_flags = stops ? 0 : SA_RESTART;
        if (sigaction(signals[installed], NULL, &previous[installed]) != 0 ||
            ((!stops || previous[installed].sa_handler != SIG_IGN) &&
             sigaction(signals[installed], &action, NULL) != 0))
            return open_failed(open_handler_failed, os_error);
    }
    struct termios mode = original;
    mode.c_lflag &= ~(tcflag_t)(ICANON | ECHO | ISIG | IEXTEN);
    mode.c_iflag &= ~(tcflag_t)(IXON | ICRNL | INLCR | IGNCR | ISTRIP);
    mode.c_cc[VMIN] = 1;
    mode.c_cc[VTIME] = 0;
    if (!set_mode(&mode)) return open_failed(open_mode_failed, os_error);
    mode_changed = 1;
    return 0;
}

int oriel_tty_signal_status(void) {
    const int sig = interrupted_signal();
    return sig ? 128 + sig : 0;
}

extern int oriel_tty_exit_requested(void);

/* Shared with the live Zig input decoder. Return len when no quit is present. */
extern size_t oriel_tty_quit_offset(const unsigned char *bytes, size_t len);

static int staged_quit(void) {
    while (searched < staged_len) {
        const size_t start = (staged_head + searched) & (staged_cap - 1);
        const size_t queued = staged_len - searched;
        const size_t until_wrap = staged_cap - start;
        const size_t span = queued < until_wrap ? queued : until_wrap;
        const size_t offset = oriel_tty_quit_offset(staged + start, span);
        searched += offset;
        if (offset < span) return 1;
    }
    return 0;
}

/* Remove the oldest staged input, in order. */
static size_t take_staged(char *bytes, size_t limit) {
    const size_t count = staged_len < limit ? staged_len : limit;
    const size_t end = staged_cap - staged_head;
    const size_t first = count < end ? count : end;
    memcpy(bytes, staged + staged_head, first);
    memcpy(bytes + first, staged, count - first);
    staged_head = (staged_head + count) & (staged_cap - 1);
    staged_len -= count;
    searched = searched > count ? searched - count : 0;
    return count;
}

/* Every staged byte is kept in order, including if growth fails. */
enum stage_result { stage_ready, stage_full, stage_no_memory };
static enum stage_result make_room(void) {
    if (staged_len < staged_cap) return stage_ready;
    if (staged_cap >= staged_limit) return stage_full;
    const size_t grown_cap = staged_cap * 2;
    /* A transient paste should return its pages when the queue drains. */
    unsigned char *grown = mmap(NULL, grown_cap, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (grown == MAP_FAILED) return stage_no_memory;
    const size_t first = staged_cap - staged_head;
    memcpy(grown, staged + staged_head, first);
    memcpy(grown + first, staged, staged_head);
    if (staged != staged_bytes) munmap(staged, staged_cap);
    staged = grown;
    staged_head = 0;
    staged_cap = grown_cap;
    return stage_ready;
}

/* Take input while the output is stalled. */
static void stage_input(short events) {
    if (!(events & (POLLIN | POLLHUP))) {
        if (events & (POLLERR | POLLNVAL)) input_closed = 1;
        return;
    }
    /* Up to the ring's end; the next poll takes the rest. */
    const size_t tail = (staged_head + staged_len) & (staged_cap - 1);
    const size_t room = staged_cap - staged_len;
    const size_t span = staged_cap - tail;
    const ssize_t taken = read(STDIN_FILENO, staged + tail, room < span ? room : span);
    if (taken > 0) staged_len += (size_t)taken;
    else if (taken == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) input_closed = 1;
}

/* Keep the live session through temporary terminal stalls. Shutdown is
 * checked on every retry, even if a signal reached a worker instead.
 * Any result but `write_done` leaves the rest unwritten. From `write_quit` on
 * the reason is input that the shell has to read first: a typed quit, the end
 * of the input or a full stage. Keep `Write` in the shell in this order. */
enum { write_failed, write_done, write_quit, write_input_closed, write_stage_full, write_stage_no_memory };
static int64_t monotonic_ms(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return -1;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* A positive timeout permits only writes, and bounds the entire operation,
 * including partial writes and interruptions. Zero keeps live input enabled. */
static int write_terminal(int fd, const char *bytes, size_t len, int restore_ms) {
    const int restoring = restore_ms > 0;
    int64_t deadline = 0;
    if (restoring) {
        const int64_t now = monotonic_ms();
        if (now < 0) return write_failed;
        deadline = now + restore_ms;
    }
    while (len) {
        if (!restoring && (interrupted_signal() || oriel_tty_exit_requested())) return write_failed;
        /* A frame is flushed through several calls; every later one must
         * yield too until the shell has read the staged input. */
        if (!restoring && staged_quit()) return write_quit;
        if (!restoring && input_closed) return write_input_closed;
        int timeout_ms = 50;
        if (restoring) {
            const int64_t now = monotonic_ms();
            if (now < 0 || now >= deadline) return write_failed;
            timeout_ms = (int)(deadline - now);
        }
        const ssize_t count = write(fd, bytes, len);
        if (count > 0) {
            bytes += count;
            len -= (size_t)count;
            continue;
        }
        if (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return write_failed;
        if (restoring && count < 0 && errno == EINTR) continue;
        /* The shell reads input only between frames, so a typed quit must
         * be seen here or a paused reader would pin a frozen session.
         * With no room left the shell takes the input itself: leaving it
         * in the kernel would hide a quit until the reader resumes. */
        if (!restoring) {
            switch (make_room()) {
                case stage_ready: break;
                case stage_full: return write_stage_full;
                case stage_no_memory: return write_stage_no_memory;
            }
        }
        struct pollfd fds[2] = { { .fd = fd, .events = POLLOUT },
                                 { .fd = STDIN_FILENO, .events = POLLIN } };
        const int ready = poll(fds, restoring ? 1 : 2, timeout_ms);
        if (restoring && ready == 0) return write_failed;
        if (ready < 0) {
            if (errno != EINTR) return write_failed;
            continue;
        }
        if (fds[0].revents & (POLLNVAL | POLLERR | POLLHUP) && !(fds[0].revents & POLLOUT)) return write_failed;
        if (!restoring && fds[1].revents) stage_input(fds[1].revents);
    }
    return write_done;
}

int oriel_tty_write(const char *bytes, size_t len, int restore_ms) {
    return write_terminal(screen_fd, bytes, len, restore_ms);
}

static int reap_diagnostic(pid_t child, int64_t deadline) {
    for (;;) {
        const pid_t result = waitpid(child, NULL, WNOHANG);
        if (result == child || (result < 0 && errno != EINTR)) return 1;
        const int64_t now = monotonic_ms();
        if (now < 0 || now >= deadline) return 0;
        poll(NULL, 0, 1);
    }
}

#if defined(__linux__)
/* Use the atfork-free primitive when libc provides it. Keep compatibility
 * with libcs that only expose fork. */
extern pid_t _Fork(void) __attribute__((weak));
#endif

/* Reopening can fail even though the inherited descriptor is writable.
 * A readiness check alone cannot bound a subsequent blocking write. Keep
 * that write in a short-lived child without changing the inherited flags. */
static void report_inherited_stderr(const char *bytes, size_t len) {
    /* Keep ownership of the child's PID. A caller's SIGCHLD handler or
     * automatic reaping could consume it before we can cancel the write. */
    struct sigaction reap;
    if (sigaction(SIGCHLD, NULL, &reap) != 0 ||
        reap.sa_handler != SIG_DFL || (reap.sa_flags & SA_NOCLDWAIT)) return;
    const int64_t start = monotonic_ms();
    if (start < 0) return;
#if defined(__linux__)
    const pid_t child = _Fork ? _Fork() : fork();
#else
    const pid_t child = fork();
#endif
    if (child < 0) return;
    if (child == 0) {
        /* Only async-signal-safe operations after forking the app. */
        struct sigaction stop_write = { .sa_handler = SIG_DFL };
        sigemptyset(&stop_write.sa_mask);
        if (sigaction(SIGALRM, &stop_write, NULL) != 0) _exit(1);
        sigset_t unblock;
        sigemptyset(&unblock);
        sigaddset(&unblock, SIGALRM);
        if (sigprocmask(SIG_UNBLOCK, &unblock, NULL) != 0) _exit(1);
        /* A competing writer can fill the terminal after poll succeeds.
         * The helper still expires if its inherited descriptor blocks. */
        alarm(1);
        struct pollfd output = { .fd = STDERR_FILENO, .events = POLLOUT };
        if (poll(&output, 1, 50) != 1 || !(output.revents & POLLOUT)) _exit(1);
        while (len) {
            const ssize_t count = write(STDERR_FILENO, bytes, len);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) _exit(1);
            bytes += count;
            len -= (size_t)count;
        }
        _exit(0);
    }
    if (!reap_diagnostic(child, start + 60)) {
        kill(child, SIGKILL);
        while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    }
}

/* A failed setup has no screen descriptor. Handle terminal stderr without
 * changing the descriptor's inherited flags, or let the caller use stderr
 * normally when it was redirected. The caller has already logged the error. */
int oriel_tty_report_stderr(const char *bytes, size_t len) {
    if (!isatty(STDERR_FILENO)) return 0;
    const int fd = open_terminal_output(STDERR_FILENO);
    if (fd >= 0) {
        write_terminal(fd, bytes, len, 50);
        close(fd);
    } else {
        report_inherited_stderr(bytes, len);
    }
    return 1;
}

int oriel_tty_size(unsigned short size[2]) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) != 0) return 0;
    size[0] = ws.ws_col;
    size[1] = ws.ws_row;
    return 1;
}

/* Wait for input, a wake or the timeout (negative: none). 0 means that no
 * input was queued. */
int oriel_tty_read(char bytes[64], int timeout_ms) {
    for (;;) {
        const int sig = interrupted_signal();
        if (sig) return -sig - 1;
        if (staged_len) {
            const size_t count = take_staged(bytes, 64);
            if (!staged_len) reset_staging();
            return (int)count;
        }
        if (input_closed) return -1;
        struct pollfd fds[2] = { { .fd = STDIN_FILENO, .events = POLLIN },
                                 { .fd = wake_reader, .events = POLLIN } };
        if (poll(fds, 2, timeout_ms) < 0) {
            if (errno != EINTR) return -1;
            /* Only a completed poll shows whether input is queued. */
            timeout_ms = 0;
            continue;
        }
        if (fds[1].revents) drain_wakes();
        ssize_t received = 0;
        if (fds[0].revents & POLLIN) {
            received = read(STDIN_FILENO, bytes, 64);
            if (received > 0) return (int)received;
            if (received < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
                timeout_ms = 0;
                continue;
            }
        }
        /* A hangup's signal explains the end of the input better. */
        const int late = interrupted_signal();
        if (late) return -late - 1;
        if (fds[0].revents) return -1;
        return 0;
    }
}
#endif
