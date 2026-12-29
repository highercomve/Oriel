#pragma once
#include <stdint.h>
#include <stddef.h>
#include <pthread.h>
#include <stdio.h>
typedef void *HANDLE, *PVOID;
typedef uint32_t DWORD;
typedef int LONG, BOOL;
typedef unsigned UINT;
typedef uint16_t WCHAR;
typedef int16_t SHORT;
#define WINAPI
#define TRUE 1
#define FALSE 0
#define INFINITE 0xffffffffu
#define WAIT_OBJECT_0 0
#define WAIT_TIMEOUT 258
#define STD_INPUT_HANDLE 1
#define STD_OUTPUT_HANDLE 2
#define ENABLE_VIRTUAL_TERMINAL_PROCESSING 4
#define ENABLE_EXTENDED_FLAGS 0x80
#define ENABLE_WINDOW_INPUT 8
#define ENABLE_MOUSE_INPUT 16
#define CP_UTF8 65001
#define WC_ERR_INVALID_CHARS 0x80
enum {
    CTRL_C_EVENT,
    CTRL_BREAK_EVENT,
    CTRL_CLOSE_EVENT,
    CTRL_LOGOFF_EVENT = 5,
    CTRL_SHUTDOWN_EVENT
};
enum {
    VK_TAB = 9,
    VK_PRIOR = 0x21,
    VK_NEXT,
    VK_END,
    VK_HOME,
    VK_LEFT,
    VK_UP,
    VK_RIGHT,
    VK_DOWN,
    VK_DELETE = 0x2e,
    SHIFT_PRESSED = 0x10
};
enum { KEY_EVENT = 1, MOUSE_EVENT = 2 };
typedef pthread_mutex_t SRWLOCK;
#define SRWLOCK_INIT PTHREAD_MUTEX_INITIALIZER
#define AcquireSRWLockExclusive pthread_mutex_lock
#define ReleaseSRWLockExclusive pthread_mutex_unlock
typedef struct {
    SHORT X, Y;
} COORD;
typedef struct {
    SHORT Left, Top, Right, Bottom;
} SMALL_RECT;
typedef struct {
    SMALL_RECT srWindow;
} CONSOLE_SCREEN_BUFFER_INFO;
typedef struct {
    BOOL bKeyDown;
    uint16_t wVirtualKeyCode;
    union {
        WCHAR UnicodeChar;
    } uChar;
    DWORD dwControlKeyState;
} KEY_EVENT_RECORD;
typedef struct {
    COORD dwMousePosition;
    DWORD dwButtonState, dwControlKeyState, dwEventFlags;
} MOUSE_EVENT_RECORD;
typedef struct {
    int EventType;
    union {
        KEY_EVENT_RECORD KeyEvent;
        MOUSE_EVENT_RECORD MouseEvent;
    } Event;
} INPUT_RECORD;
typedef BOOL (*PH)(DWORD);
extern DWORD mode[3];
extern UINT cp;
extern PH handler;
extern int fail_call, calls;
extern void (*during)(void);
static inline int should_fail(void) {
    return ++calls == fail_call;
}
static inline HANDLE GetStdHandle(int n) { return (HANDLE)(intptr_t)n; }
static inline BOOL GetConsoleMode(HANDLE h, DWORD *m) {
    *m = mode[(intptr_t)h];
    return 1;
}
static inline BOOL SetConsoleMode(HANDLE h, DWORD m) {
    if (should_fail())
        return 0;
    if (during)
        during();
    mode[(intptr_t)h] = m;
    return 1;
}
static inline UINT GetConsoleOutputCP(void) { return cp; }
static inline BOOL SetConsoleOutputCP(UINT c) {
    if (should_fail())
        return 0;
    cp = c;
    return 1;
}
static inline BOOL SetConsoleCtrlHandler(PH h, BOOL add) {
    if (should_fail())
        return 0;
    handler = add ? h : NULL;
    return 1;
}
static inline HANDLE CreateEventW(void *a, int b, int c, void *d) {
    (void)a;
    (void)b;
    (void)c;
    (void)d;
    return (HANDLE)9;
}
static inline BOOL SetEvent(HANDLE h) {
    (void)h;
    return 1;
}
#define InterlockedExchange(p, v) __atomic_exchange_n(p, v, 5)
#define InterlockedExchangePointer(p, v) __atomic_exchange_n(p, v, 5)
#define InterlockedCompareExchange(p, v, c) __atomic_load_n(p, __ATOMIC_SEQ_CST)
#define InterlockedCompareExchangePointer(p, v, c)                             \
    __atomic_load_n(p, __ATOMIC_SEQ_CST)
extern INPUT_RECORD rec;
extern int queued, viewport_ok;
static inline DWORD WaitForMultipleObjects(int n, const HANDLE *h, BOOL a,
                                           DWORD t) {
    (void)n;
    (void)h;
    (void)a;
    (void)t;
    return queued ? 0 : WAIT_TIMEOUT;
}
static inline BOOL ReadConsoleInputW(HANDLE h, INPUT_RECORD *r, DWORD n,
                                     DWORD *c) {
    (void)h;
    (void)n;
    *r = rec;
    *c = 1;
    queued = 0;
    return 1;
}
static inline BOOL GetConsoleScreenBufferInfo(HANDLE h,
                                              CONSOLE_SCREEN_BUFFER_INFO *i) {
    (void)h;
    if (!viewport_ok)
        return 0;
    i->srWindow = (SMALL_RECT){5, 100, 84, 123};
    return 1;
}
static inline int WideCharToMultiByte(int a, int b, WCHAR *c, int d, char *e,
                                      int g, void *h, void *i) {
    (void)a;
    (void)b;
    (void)d;
    (void)g;
    (void)h;
    (void)i;
    e[0] = (char)c[0];
    return 1;
}
static inline DWORD GetLastError(void) { return 5; }
