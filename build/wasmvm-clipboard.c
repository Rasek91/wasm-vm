/*
 * wasmvm-clipboard.so: a Weston module that shares the desktop's clipboard (the Wayland
 * selection, text only) with the wasm-vm page, through the virtio-console's plain port
 * org.wasm-vm.clipboard (src/engine/dev/virtio/console.zig; web/clipboard.js is the page's end).
 * The desktop demo image builds it (build/demo-image.sh) and weston.sh loads it (--modules).
 *
 * Weston has no data-control protocol (wl-copy and wl-paste --watch can't work there) and tells
 * only the client with the keyboard focus what the selection is, so this runs inside the
 * compositor: it hears every new selection (weston_seat's selection_signal), reads its text as a
 * client pasting would (the source's send() into a pipe) and writes it to the port; text from the
 * page becomes the selection as a source of its own, which Weston offers to the focused client
 * as any other (weston-terminal's Ctrl+Shift+V pastes it).
 *
 * The port carries lines, both ways:
 *   R\n               (to the page) the module is there: the page shows its Clipboard button
 *   S <base64>\n      the clipboard's text (UTF-8), from the guest or for it
 *   A\n               (to the page) the page's text is the selection now (the page then sends
 *                     Ctrl+Shift+V when it asked to paste)
 * A line that isn't one of these is skipped, so a reader that starts in the middle of one (the
 * port opened again) is in step from the next.
 *
 * Without the port (another machine, check mode) the module does nothing.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <libweston/libweston.h>

#define PORT_NAME "org.wasm-vm.clipboard"
/* The most text taken either way: more is cut (a guest's selection) or skipped (the page's). */
#define MAX_TEXT (1 << 20)
#define MAX_LINE (MAX_TEXT / 3 * 4 + 16)

static const char *const text_types[] = {
	"text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "TEXT", "STRING",
};
#define N_TEXT_TYPES (sizeof text_types / sizeof text_types[0])

struct agent {
	struct weston_compositor *compositor;
	struct wl_event_loop *loop;
	int port;
	struct wl_event_source *port_source;
	bool writing; /* port_source waits for room to write too */
	/* What waits to go to the page, and the line coming from it. */
	char *out;
	size_t out_len, out_cap;
	char *in;
	size_t in_len;
	bool skipping; /* a line too long: skipped up to its end */
	/* The guest's selection being read: its pipe, and the text so far. */
	int read_fd;
	struct wl_event_source *read_source;
	char *reading;
	size_t reading_len;
	/* The last text that went either way: the same text isn't sent back. */
	char *last;
	size_t last_len;
	struct wl_listener seat_created;
};

/* The page's text as a selection: sent to every client that pastes it. */
struct text_source {
	struct weston_data_source base;
	struct agent *agent;
	char *text;
	size_t len;
	int refs;
};

struct text_send {
	struct text_source *source;
	struct wl_event_source *event;
	size_t at;
};

static void port_update(struct agent *a);

static const char b64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static bool
out_reserve(struct agent *a, size_t n)
{
	if (a->out_len + n <= a->out_cap)
		return true;
	size_t cap = a->out_cap ? a->out_cap : 4096;
	while (cap < a->out_len + n)
		cap *= 2;
	char *p = realloc(a->out, cap);
	if (!p)
		return false;
	a->out = p;
	a->out_cap = cap;
	return true;
}

static void
send_line(struct agent *a, char type, const char *text, size_t len)
{
	if (!out_reserve(a, 4 + (len + 2) / 3 * 4))
		return;
	char *o = a->out + a->out_len;
	*o++ = type;
	if (text) {
		*o++ = ' ';
		for (size_t i = 0; i < len; i += 3) {
			uint32_t v = (uint8_t)text[i] << 16;
			if (i + 1 < len)
				v |= (uint8_t)text[i + 1] << 8;
			if (i + 2 < len)
				v |= (uint8_t)text[i + 2];
			*o++ = b64[v >> 18 & 63];
			*o++ = b64[v >> 12 & 63];
			*o++ = i + 1 < len ? b64[v >> 6 & 63] : '=';
			*o++ = i + 2 < len ? b64[v & 63] : '=';
		}
	}
	*o++ = '\n';
	a->out_len = o - a->out;
	port_update(a);
}

static void
remember(struct agent *a, const char *text, size_t len)
{
	char *p = malloc(len ? len : 1);
	if (!p)
		return;
	memcpy(p, text, len);
	free(a->last);
	a->last = p;
	a->last_len = len;
}

static bool
same_as_last(struct agent *a, const char *text, size_t len)
{
	return a->last && a->last_len == len && memcmp(a->last, text, len) == 0;
}

/* --- The page's text as the selection --- */

static void
text_source_unref(struct text_source *s)
{
	if (--s->refs > 0)
		return;
	wl_signal_emit(&s->base.destroy_signal, &s->base);
	char **t;
	wl_array_for_each(t, &s->base.mime_types)
		free(*t);
	wl_array_release(&s->base.mime_types);
	free(s->text);
	free(s);
}

static int
text_send_data(int fd, uint32_t mask, void *data)
{
	struct text_send *t = data;
	ssize_t n = 0;
	if (t->at < t->source->len)
		n = write(fd, t->source->text + t->at, t->source->len - t->at);
	if (n > 0)
		t->at += n;
	if (t->at >= t->source->len || (n < 0 && errno != EAGAIN && errno != EINTR)) {
		wl_event_source_remove(t->event);
		close(fd);
		text_source_unref(t->source);
		free(t);
	}
	return 0;
}

static void
text_source_accept(struct weston_data_source *base, uint32_t serial, const char *mime_type)
{
}

static void
text_source_send(struct weston_data_source *base, const char *mime_type, int32_t fd)
{
	struct text_source *s = wl_container_of(base, s, base);
	struct text_send *t = calloc(1, sizeof *t);
	if (!t) {
		close(fd);
		return;
	}
	fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
	t->source = s;
	t->event = wl_event_loop_add_fd(s->agent->loop, fd, WL_EVENT_WRITABLE, text_send_data, t);
	if (!t->event) {
		close(fd);
		free(t);
		return;
	}
	s->refs++;
}

static void
text_source_release(void *data)
{
	text_source_unref(data);
}

/* Another selection replaced it. Weston calls this before it lets go of the source itself, so the
 * source goes later, from the event loop: destroyed now, Weston would see the selection gone and
 * its clipboard put back the old one in the middle of setting the new one. */
static void
text_source_cancel(struct weston_data_source *base)
{
	struct text_source *s = wl_container_of(base, s, base);
	if (!wl_event_loop_add_idle(s->agent->loop, text_source_release, s))
		text_source_unref(s);
}

static bool
is_ours(struct weston_data_source *source)
{
	return source && source->accept == text_source_accept;
}

static void
set_selection(struct agent *a, char *text, size_t len)
{
	struct weston_seat *seat;
	wl_list_for_each(seat, &a->compositor->seat_list, link) {
		struct text_source *s = calloc(1, sizeof *s);
		if (!s)
			break;
		s->text = malloc(len ? len : 1);
		if (!s->text) {
			free(s);
			break;
		}
		memcpy(s->text, text, len);
		s->len = len;
		s->agent = a;
		s->refs = 1;
		wl_signal_init(&s->base.destroy_signal);
		wl_array_init(&s->base.mime_types);
		for (size_t i = 0; i < N_TEXT_TYPES; i++) {
			char **t = wl_array_add(&s->base.mime_types, sizeof *t);
			if (t)
				*t = strdup(text_types[i]);
		}
		s->base.accept = text_source_accept;
		s->base.send = text_source_send;
		s->base.cancel = text_source_cancel;
		/* A serial newer than any selection's: Weston keeps a selection set with an older one. */
		weston_seat_set_selection(seat, &s->base, wl_display_next_serial(a->compositor->wl_display));
	}
	remember(a, text, len);
	send_line(a, 'A', NULL, 0);
}

static int
b64_value(char c)
{
	const char *p = c ? strchr(b64, c) : NULL;
	return p ? (int)(p - b64) : -1;
}

/* A line from the page (without its \n). */
static void
page_line(struct agent *a, char *line, size_t len)
{
	if (len < 2 || line[0] != 'S' || line[1] != ' ')
		return;
	char *text = malloc(len);
	if (!text)
		return;
	size_t n = 0;
	uint32_t v = 0;
	int bits = 0;
	for (size_t i = 2; i < len && line[i] != '='; i++) {
		int d = b64_value(line[i]);
		if (d < 0) {
			free(text);
			return;
		}
		v = v << 6 | d;
		bits += 6;
		if (bits >= 8) {
			bits -= 8;
			text[n++] = v >> bits & 0xff;
		}
	}
	set_selection(a, text, n);
	free(text);
}

/* --- The guest's selection to the page --- */

static void
stop_reading(struct agent *a)
{
	if (a->read_source) {
		wl_event_source_remove(a->read_source);
		a->read_source = NULL;
	}
	if (a->read_fd >= 0) {
		close(a->read_fd);
		a->read_fd = -1;
	}
	free(a->reading);
	a->reading = NULL;
	a->reading_len = 0;
}

static int
selection_data(int fd, uint32_t mask, void *data)
{
	struct agent *a = data;
	char buf[16384];
	ssize_t n = read(fd, buf, sizeof buf);
	if (n < 0 && (errno == EAGAIN || errno == EINTR))
		return 0;
	if (n > 0) {
		size_t take = a->reading_len + n > MAX_TEXT ? MAX_TEXT - a->reading_len : (size_t)n;
		char *p = realloc(a->reading, a->reading_len + take + 1);
		if (!p) {
			stop_reading(a);
			return 0;
		}
		a->reading = p;
		memcpy(a->reading + a->reading_len, buf, take);
		a->reading_len += take;
		if (a->reading_len < MAX_TEXT)
			return 0;
	}
	/* The end (or an error, or as much as is taken): what came is the text. */
	if (a->reading && !same_as_last(a, a->reading, a->reading_len)) {
		remember(a, a->reading, a->reading_len);
		send_line(a, 'S', a->reading, a->reading_len);
	}
	stop_reading(a);
	return 0;
}

struct seat_watch {
	struct agent *agent;
	struct wl_listener selection;
	struct wl_listener destroy;
};

static void
seat_selection(struct wl_listener *listener, void *data)
{
	struct seat_watch *w = wl_container_of(listener, w, selection);
	struct agent *a = w->agent;
	struct weston_seat *seat = data;
	struct weston_data_source *source = seat->selection_data_source;
	if (!source || is_ours(source))
		return;
	/* Its text in the first of text_types it offers. */
	const char *type = NULL;
	for (size_t i = 0; i < N_TEXT_TYPES && !type; i++) {
		char **t;
		wl_array_for_each(t, &source->mime_types) {
			if (*t && strcmp(*t, text_types[i]) == 0)
				type = text_types[i];
		}
	}
	if (!type)
		return;
	int p[2];
	if (pipe2(p, O_CLOEXEC | O_NONBLOCK) < 0)
		return;
	/* A newer selection replaces one still being read. */
	stop_reading(a);
	a->read_fd = p[0];
	a->read_source = wl_event_loop_add_fd(a->loop, p[0], WL_EVENT_READABLE, selection_data, a);
	if (!a->read_source) {
		close(p[0]);
		close(p[1]);
		a->read_fd = -1;
		return;
	}
	/* (send() takes the write end: it hands it to the client, or Weston's clipboard, and closes it.) */
	source->send(source, type, p[1]);
}

static void
seat_destroyed(struct wl_listener *listener, void *data)
{
	struct seat_watch *w = wl_container_of(listener, w, destroy);
	wl_list_remove(&w->selection.link);
	wl_list_remove(&w->destroy.link);
	free(w);
}

static void
watch_seat(struct agent *a, struct weston_seat *seat)
{
	struct seat_watch *w = calloc(1, sizeof *w);
	if (!w)
		return;
	w->agent = a;
	w->selection.notify = seat_selection;
	w->destroy.notify = seat_destroyed;
	wl_signal_add(&seat->selection_signal, &w->selection);
	wl_signal_add(&seat->destroy_signal, &w->destroy);
}

static void
seat_created(struct wl_listener *listener, void *data)
{
	struct agent *a = wl_container_of(listener, a, seat_created);
	watch_seat(a, data);
}

/* --- The port --- */

static int
port_data(int fd, uint32_t mask, void *data)
{
	struct agent *a = data;
	if (mask & WL_EVENT_WRITABLE) {
		while (a->out_len > 0) {
			ssize_t n = write(fd, a->out, a->out_len);
			if (n <= 0)
				break;
			memmove(a->out, a->out + n, a->out_len - n);
			a->out_len -= n;
		}
		port_update(a);
	}
	if (mask & WL_EVENT_READABLE) {
		char buf[16384];
		ssize_t n;
		while ((n = read(fd, buf, sizeof buf)) > 0) {
			for (ssize_t i = 0; i < n; i++) {
				if (buf[i] == '\n') {
					if (!a->skipping)
						page_line(a, a->in, a->in_len);
					a->in_len = 0;
					a->skipping = false;
				} else if (a->in_len < MAX_LINE) {
					a->in[a->in_len++] = buf[i];
				} else {
					a->skipping = true;
				}
			}
		}
		if (n == 0) {
			/* The host closed its end (never, from the page): stop listening. */
			weston_log("wasmvm-clipboard: the port was closed\n");
			wl_event_source_remove(a->port_source);
			a->port_source = NULL;
		}
	}
	return 0;
}

static void
port_update(struct agent *a)
{
	if (!a->port_source)
		return;
	if (a->out_len > 0) {
		/* Right away where the port takes it; the rest when it has room. */
		ssize_t n;
		while (a->out_len > 0 && (n = write(a->port, a->out, a->out_len)) > 0) {
			memmove(a->out, a->out + n, a->out_len - n);
			a->out_len -= n;
		}
	}
	bool want = a->out_len > 0;
	if (want != a->writing) {
		wl_event_source_fd_update(a->port_source, WL_EVENT_READABLE | (want ? WL_EVENT_WRITABLE : 0));
		a->writing = want;
	}
}

/* /dev/vportNpM of the port named PORT_NAME (sysfs's virtio-ports/<dev>/name), or -1. */
static int
open_port(void)
{
	DIR *d = opendir("/sys/class/virtio-ports");
	if (!d)
		return -1;
	struct dirent *e;
	int fd = -1;
	while (fd < 0 && (e = readdir(d))) {
		if (e->d_name[0] == '.')
			continue;
		char path[512], name[128] = "";
		snprintf(path, sizeof path, "/sys/class/virtio-ports/%s/name", e->d_name);
		FILE *f = fopen(path, "re");
		if (!f)
			continue;
		if (fgets(name, sizeof name, f))
			name[strcspn(name, "\n")] = 0;
		fclose(f);
		if (strcmp(name, PORT_NAME) != 0)
			continue;
		snprintf(path, sizeof path, "/dev/%s", e->d_name);
		fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOCTTY);
		if (fd < 0)
			weston_log("wasmvm-clipboard: %s: %s\n", path, strerror(errno));
	}
	closedir(d);
	return fd;
}

WL_EXPORT int
wet_module_init(struct weston_compositor *compositor, int *argc, char *argv[])
{
	int port = open_port();
	if (port < 0) {
		weston_log("wasmvm-clipboard: no virtio port named " PORT_NAME ": no clipboard sharing\n");
		return 0;
	}
	/* A client that closes its end of a paste before it has all of it (or Weston's clipboard that
	 * stops reading) would kill Weston with SIGPIPE: the write fails with EPIPE instead. */
	signal(SIGPIPE, SIG_IGN);
	struct agent *a = calloc(1, sizeof *a);
	if (!a || !(a->in = malloc(MAX_LINE))) {
		close(port);
		free(a);
		return -1;
	}
	a->compositor = compositor;
	a->loop = wl_display_get_event_loop(compositor->wl_display);
	a->port = port;
	a->read_fd = -1;
	a->port_source = wl_event_loop_add_fd(a->loop, port, WL_EVENT_READABLE, port_data, a);
	struct weston_seat *seat;
	wl_list_for_each(seat, &compositor->seat_list, link)
		watch_seat(a, seat);
	a->seat_created.notify = seat_created;
	wl_signal_add(&compositor->seat_created_signal, &a->seat_created);
	weston_log("wasmvm-clipboard: sharing the clipboard with the page over " PORT_NAME "\n");
	send_line(a, 'R', NULL, 0);
	return 0;
}
