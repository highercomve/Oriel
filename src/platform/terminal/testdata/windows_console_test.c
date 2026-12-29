#define _WIN32
#include "../tty.c"
#undef NDEBUG
#include <assert.h>
#include <stdatomic.h>
#include <unistd.h>
DWORD mode[3];
UINT cp;
PH handler;
int fail_call, calls;
void (*during)(void);
INPUT_RECORD rec;
int queued, viewport_ok = 1;
static int seen[6];
int oriel_tty_mouse(unsigned b, unsigned fl, int c, int r, int cs, int rs,
                    char *o) {
    int v[] = {(int)b, (int)fl, c, r, cs, rs};
    memcpy(seen, v, sizeof v);
    o[0] = 'x';
    return 1;
}
static void reset(void) {
    mode[1] = 0x1f7;
    mode[2] = 3;
    cp = 850;
    handler = 0;
    fail_call = calls = 0;
}
static int intact(void) {
    return mode[1] == 0x1f7 && mode[2] == 3 && cp == 850 && !handler;
}
static pthread_t th;
static int started;
static atomic_int returned;
static PH h2;
static void *closer(void *x) {
    (void)x;
    h2(CTRL_CLOSE_EVENT);
    returned = 1;
    return 0;
}
/* A close event lands in the middle of the UI thread's open or restore. */
static void hit(void) {
    if (started || !handler)
        return;
    started = 1;
    h2 = handler;
    assert(pthread_create(&th, 0, closer, 0) == 0);
    usleep(20000);
    assert(!returned);
}
int main(void) {
    for (int n = 1; n <= 4; ++n) {
        reset();
        fail_call = n;
        int e = 0, want[] = {open_handler_failed, open_mode_failed,
                             open_mode_failed, open_mode_failed};
        assert(oriel_tty_open(&e) == want[n - 1] && e == 5);
        assert(intact());
        assert(!oriel_tty_restore());
    }
    int e;
    int bits[] = {1, 4, 2, 8};
    for (int n = 0; n < 4; ++n) {
        reset();
        assert(!oriel_tty_open(&e) && !intact());
        calls = 0;
        fail_call = n + 1;
        assert(oriel_tty_restore() == bits[n]);
        assert(!intact());
        assert(!oriel_tty_restore());
        oriel_tty_close();
        assert(intact());
        assert(!oriel_tty_restore());
    }
    /* A successful restore returns the original console mode. */
    reset();
    fail_call = 0;
    assert(!oriel_tty_open(&e));
    assert(!intact());
    mode[1] = 1;
    assert(!oriel_tty_restore());
    oriel_tty_close();
    assert(intact());
    char b[64];
    reset();
    assert(!oriel_tty_open(&e));
    rec = (INPUT_RECORD){.EventType = MOUSE_EVENT,
                         .Event.MouseEvent = {.dwMousePosition = {4, 99}}};
    queued = 1;
    assert(oriel_tty_read(b, 0) == 1 && seen[2] == 0 && seen[3] == 0 &&
           seen[4] == 80 && seen[5] == 24);
    viewport_ok = 0;
    queued = 1;
    assert(oriel_tty_read(b, 0) == 1 && seen[4] == 0 && seen[5] == 0);
    /* close during restore: the handler waits, everything is undone */
    during = hit;
    assert(!oriel_tty_restore());
    during = 0;
    pthread_join(th, 0);
    assert(started && returned && intact());
    closing = 0;
    started = returned = 0;
    reset();
    /* close during open: the handler waits, then undoes the whole open */
    during = hit;
    assert(!oriel_tty_open(&e));
    during = 0;
    pthread_join(th, 0);
    assert(mode[1] == 0x1f7 && mode[2] == 3 && cp == 850);
    assert(!oriel_tty_restore());
    oriel_tty_close();
    assert(intact());
    assert(oriel_tty_open(&e) == open_mode_failed && intact());
    reset();
    closing = 0;
    assert(!oriel_tty_open(&e) && !oriel_tty_signal_status());
    handler(CTRL_C_EVENT);
    assert(oriel_tty_signal_status() == 130 && oriel_tty_read(b, 0) == -3);
    oriel_tty_restore();
    puts("windows ownership ok");
}
