/* ptt-keys: presses one key combination, e.g. `ptt-keys ctrl v`.
 *
 * Why a separate C program: on Wayland no app may press keys in another app.
 * KWin (KDE's window manager) makes an exception for programs whose .desktop
 * file asks for the "fake input" interface, and it recognises a program by the
 * path of its executable. For a Python script that path is Python itself, so
 * granting it would let every Python script on this computer press keys. This
 * tiny program does nothing else, so it is the only thing that gets the right.
 *
 * It speaks the Wayland wire format directly (a handful of messages) so that
 * building it needs only a C compiler, no extra packages.
 *
 * --serve keeps running and presses what it reads from its input. The app uses
 * that because of Chrome: when a keyboard appears or goes away, Chrome sets up its
 * keyboard connection again and loses keys pressed at that very moment. So the
 * app starts this when you begin to speak, long before the paste.
 *
 * Exit codes: 0 pressed, 2 bad arguments, 3 not permitted by KWin, 4 no Wayland.
 */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

enum { DISPLAY = 1, REGISTRY = 2, MAX_KEYS = 8 };

static int sock;
static uint32_t next_id = 3; /* Wayland insists on object ids without gaps */
static uint32_t fake_name, fake_version;

/* Key numbers from linux/input-event-codes.h: physical positions, so they do
 * not depend on the keyboard layout beyond where C and V sit. */
static const struct { const char *name; uint32_t code; } KEYS[] = {
    {"ctrl", 29}, {"shift", 42}, {"alt", 56}, {"ralt", 100},
    {"v", 47}, {"c", 46}, {"insert", 110}, {"enter", 28},
};

static uint32_t keycode(const char *name) {
    for (size_t i = 0; i < sizeof KEYS / sizeof *KEYS; i++)
        if (!strcmp(name, KEYS[i].name)) return KEYS[i].code;
    return 0;
}

static void die(int code, const char *why) {
    fprintf(stderr, "ptt-keys: %s\n", why);
    exit(code);
}

/* A message is: object id, then size<<16 | opcode, then the arguments. */
static void send_msg(uint32_t object, uint32_t opcode, const uint32_t *args, size_t words) {
    uint32_t buf[64];
    if (words > 60) die(4, "message too long");
    buf[0] = object;
    buf[1] = (uint32_t)((words + 2) * 4) << 16 | opcode;
    if (words) memcpy(buf + 2, args, words * 4);
    size_t len = (words + 2) * 4;
    if (send(sock, buf, len, MSG_NOSIGNAL) != (ssize_t)len) die(4, "connection lost");
}

/* Strings travel as length (with the final zero) + bytes padded to 4. */
static size_t put_string(uint32_t *out, const char *text) {
    uint32_t len = (uint32_t)strlen(text) + 1;
    size_t words = (len + 3) / 4;
    out[0] = len;
    memset(out + 1, 0, words * 4);
    memcpy(out + 1, text, len);
    return words + 1;
}

static void read_all(void *into, size_t len) {
    for (size_t got = 0; got < len;) {
        ssize_t n = recv(sock, (char *)into + got, len - got, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) die(4, "no answer from the window manager");
        got += (size_t)n;
    }
}

/* Waits until KWin has handled everything sent so far. */
static void roundtrip(void) {
    uint32_t callback = next_id++;
    send_msg(DISPLAY, 0, &callback, 1); /* wl_display.sync */
    for (;;) {
        uint32_t head[2];
        static uint32_t body[16384];
        read_all(head, sizeof head);
        uint32_t size = head[1] >> 16, opcode = head[1] & 0xffff;
        if (size < 8 || size - 8 > sizeof body) die(4, "bad message");
        read_all(body, size - 8);
        if (head[0] == DISPLAY && opcode == 0) die(4, "the window manager reported an error");
        if (head[0] == REGISTRY && opcode == 0 && size >= 20) { /* global: name, interface, version */
            uint32_t len = body[1];
            if (len <= size - 20 && len > 0 && ((char *)(body + 2))[len - 1] == 0 &&
                !strcmp((char *)(body + 2), "org_kde_kwin_fake_input")) {
                fake_name = body[0];
                fake_version = body[2 + (len + 3) / 4];
            }
        }
        if (head[0] == callback) return;
    }
}

static void connect_wayland(void) {
    const char *display = getenv("WAYLAND_DISPLAY"), *dir = getenv("XDG_RUNTIME_DIR");
    if (!display || !*display) display = "wayland-0";
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    int n = display[0] == '/'
        ? snprintf(addr.sun_path, sizeof addr.sun_path, "%s", display)
        : snprintf(addr.sun_path, sizeof addr.sun_path, "%s/%s", dir ? dir : "", display);
    if (n < 0 || (size_t)n >= sizeof addr.sun_path) die(4, "socket path too long");
    sock = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct timeval patience = {.tv_sec = 2};
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &patience, sizeof patience);
    if (sock < 0 || connect(sock, (struct sockaddr *)&addr, sizeof addr)) die(4, "no Wayland session");
}

static uint32_t fake;

/* Creates our pretend keyboard. KWin announces it to every app, see --serve. */
static void plug_in(void) {
    uint32_t args[32];
    size_t n = 0;
    fake = next_id++;
    args[n++] = fake_name;
    n += put_string(args + n, "org_kde_kwin_fake_input");
    args[n++] = 4;
    args[n++] = fake;
    send_msg(REGISTRY, 0, args, n); /* wl_registry.bind */
    n = put_string(args, "PTT Dictation");
    n += put_string(args + n, "Paste dictated text");
    send_msg(fake, 0, args, n); /* authenticate */
    roundtrip();
}

/* Down in order, up in reverse: exactly what fingers do. */
static void press(const uint32_t *codes, int count, int hold_ms) {
    for (int i = 0; i < count; i++) send_msg(fake, 10, (uint32_t[]){codes[i], 1}, 2);
    roundtrip();
    if (hold_ms > 0) usleep((useconds_t)hold_ms * 1000);
    for (int i = count - 1; i >= 0; i--) send_msg(fake, 10, (uint32_t[]){codes[i], 0}, 2);
    roundtrip();
}

/* One line in ("ctrl v"), one line out ("ok"), until the input closes. */
static int serve(void) {
    char line[128];
    puts("ready");
    fflush(stdout);
    while (fgets(line, sizeof line, stdin)) {
        uint32_t codes[MAX_KEYS];
        int count = 0;
        for (char *word = strtok(line, " \n"); word; word = strtok(NULL, " \n")) {
            uint32_t code = keycode(word);
            if (!code || count == MAX_KEYS) die(2, "unknown key");
            codes[count++] = code;
        }
        press(codes, count, 0);
        puts("ok");
        fflush(stdout);
    }
    return 0;
}

int main(int argc, char **argv) {
    static const char usage[] = "usage: ptt-keys --check | --serve | [--hold MS] KEY...";
    uint32_t codes[MAX_KEYS];
    int count = 0, hold_ms = 0, check = 0, serving = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--check")) { check = 1; continue; }
        if (!strcmp(argv[i], "--serve")) { serving = 1; continue; }
        if (!strcmp(argv[i], "--hold") && i + 1 < argc) { hold_ms = atoi(argv[++i]); continue; }
        uint32_t code = keycode(argv[i]);
        if (!code || count == MAX_KEYS) die(2, usage);
        codes[count++] = code;
    }
    if (!count && !check && !serving) die(2, usage);

    connect_wayland();
    uint32_t registry = REGISTRY;
    send_msg(DISPLAY, 1, &registry, 1); /* wl_display.get_registry */
    roundtrip();
    /* KWin only announces the interface to programs that may use it. */
    if (!fake_name) die(3, "KWin has not given this program permission to press keys");
    if (fake_version < 4) die(3, "this KWin cannot press keyboard keys");
    if (check) return 0;

    plug_in();
    if (serving) return serve();
    press(codes, count, hold_ms);
    return 0;
}
