/*
 * wasmvm-x11-agent: the X11 desktop's (XFCE on Xorg) end of the wasm-vm page's clipboard and
 * display, what wasmvm-clipboard.so is for Weston. The desktop demo image builds it
 * (build/demo-image.sh) and the XFCE session (wasmvm-xsession) starts it. It
 *   - shares the clipboard (the CLIPBOARD selection, text only) with the page through the
 *     virtio-console's plain port org.wasm-vm.clipboard (src/engine/dev/virtio/console.zig;
 *     web/clipboard.js is the page's end), both ways: a new selection's owner (XFixes tells) is
 *     asked for its text, which goes to the page; text from the page becomes the selection, owned
 *     by this agent's window, which hands it to any client that pastes it (xfce4-terminal's
 *     Ctrl+Shift+V);
 *   - tells the page that the desktop is up ("R XFCE"): once a window of the class given with
 *     --ready-class (the session's first terminal) is managed (the window manager's
 *     _NET_CLIENT_LIST has it), which it makes the active window (with the keyboard), or
 *     --ready-timeout seconds after it started (that window gets the keyboard once it comes);
 *   - follows the page's display size: when an output is plugged in or unplugged (the page's
 *     resize, src/engine/dev/virtio/gpu.zig: the output is unplugged and plugged in again with the
 *     new mode), `xrandr --auto` gives the connected ones their preferred mode and turns off the
 *     others (which lets go of the old mode, so the new one comes).
 *
 * The port carries lines, both ways (as wasmvm-clipboard.c's):
 *   R[ <name>]\n      (to the page) the desktop is up: the page shows its Clipboard button
 *   S <base64>\n      the clipboard's text (UTF-8), from the guest or for it
 *   A\n               (to the page) the page's text is the selection now (the page then sends
 *                     Ctrl+Shift+V when it asked to paste)
 * A line that isn't one of these is skipped.
 *
 * Without the port (another machine, check mode) it only follows the display.
 *   wasmvm-x11-agent [--ready-class <WM_CLASS>] [--ready-timeout <s>] [--name <desktop>]
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>

#include <xcb/randr.h>
#include <xcb/xcb.h>
#include <xcb/xfixes.h>

#define PORT_NAME "org.wasm-vm.clipboard"
/* The most text taken either way: more is cut (a guest's selection) or skipped (the page's). */
#define MAX_TEXT (1 << 20)
#define MAX_LINE (MAX_TEXT / 3 * 4 + 16)
/* How long after a plug or unplug the outputs are set (more events may follow). */
#define RANDR_DELAY_MS 200

enum atom {
	CLIPBOARD, UTF8_STRING, STRING, TEXT, TEXT_PLAIN_UTF8, TEXT_PLAIN, TARGETS, TIMESTAMP, INCR,
	MULTIPLE, PROPERTY, NET_CLIENT_LIST, NET_ACTIVE_WINDOW, N_ATOMS
};
static const char *const atom_names[N_ATOMS] = {
	"CLIPBOARD", "UTF8_STRING", "STRING", "TEXT", "text/plain;charset=utf-8", "text/plain",
	"TARGETS", "TIMESTAMP", "INCR", "MULTIPLE", "_WASMVM_CLIPBOARD", "_NET_CLIENT_LIST",
	"_NET_ACTIVE_WINDOW",
};
/* The targets the page's text is offered as, after TARGETS and TIMESTAMP. */
static const enum atom text_targets[] = { UTF8_STRING, TEXT_PLAIN_UTF8, STRING, TEXT, TEXT_PLAIN };
#define N_TEXT_TARGETS (sizeof text_targets / sizeof text_targets[0])

static xcb_connection_t *conn;
static xcb_window_t root, win;
static xcb_atom_t atoms[N_ATOMS];
static uint8_t xfixes_event, randr_event;
static bool randr;

static int port = -1;
/* What waits to go to the page, and the line coming from it. */
static char *out;
static size_t out_len, out_cap;
static char *in;
static size_t in_len;
static bool skipping;

/* The page's text, while this agent owns the selection. */
static char *owned;
static size_t owned_len;
static xcb_timestamp_t owned_time;
/* The guest's selection being read: the target asked for, INCR's pieces, the text so far. */
static bool converting, incr;
static xcb_atom_t converting_target;
static char *reading;
static size_t reading_len;
/* The last text that went either way: the same text isn't sent back. */
static char *last;
static size_t last_len;

static const char *ready_class = "xfce4-terminal";
static const char *desktop_name = "XFCE";
static bool ready_sent, activated;
static long long ready_deadline, randr_due;
/* The outputs' connection states as last seen (a few outputs at most). */
static struct { xcb_randr_output_t output; uint8_t connection; } outputs[8];

static long long
now_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static const char b64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/* --- The port --- */

static void
port_flush(void)
{
	while (port >= 0 && out_len > 0) {
		ssize_t n = write(port, out, out_len);
		if (n <= 0)
			break;
		memmove(out, out + n, out_len - n);
		out_len -= n;
	}
}

static void
send_line(char type, const char *word, const char *text, size_t len)
{
	if (port < 0)
		return;
	size_t need = out_len + 4 + (word ? strlen(word) + 1 : 0) + (len + 2) / 3 * 4;
	if (need > out_cap) {
		size_t cap = out_cap ? out_cap : 4096;
		while (cap < need)
			cap *= 2;
		char *p = realloc(out, cap);
		if (!p)
			return;
		out = p;
		out_cap = cap;
	}
	char *o = out + out_len;
	*o++ = type;
	if (word) {
		*o++ = ' ';
		memcpy(o, word, strlen(word));
		o += strlen(word);
	}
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
	out_len = o - out;
	port_flush();
}

static void
remember(const char *text, size_t len)
{
	char *p = malloc(len ? len : 1);
	if (!p)
		return;
	memcpy(p, text, len);
	free(last);
	last = p;
	last_len = len;
}

static bool
same_as_last(const char *text, size_t len)
{
	return last && last_len == len && memcmp(last, text, len) == 0;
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
			fprintf(stderr, "wasmvm-x11-agent: %s: %s\n", path, strerror(errno));
	}
	closedir(d);
	return fd;
}

/* --- The page's text as the selection --- */

static void
own_selection(const char *text, size_t len)
{
	char *p = malloc(len ? len : 1);
	if (!p)
		return;
	memcpy(p, text, len);
	free(owned);
	owned = p;
	owned_len = len;
	/* (The server's time now: CurrentTime, as xclip and xsel take it.) */
	owned_time = XCB_CURRENT_TIME;
	xcb_set_selection_owner(conn, win, atoms[CLIPBOARD], XCB_CURRENT_TIME);
	xcb_get_selection_owner_reply_t *r =
		xcb_get_selection_owner_reply(conn, xcb_get_selection_owner(conn, atoms[CLIPBOARD]), NULL);
	bool ours = r && r->owner == win;
	free(r);
	if (!ours) {
		free(owned);
		owned = NULL;
		return;
	}
	remember(text, len);
	send_line('A', NULL, NULL, 0);
}

static int
b64_value(char c)
{
	const char *p = c ? strchr(b64, c) : NULL;
	return p ? (int)(p - b64) : -1;
}

/* A line from the page (without its \n). */
static void
page_line(char *line, size_t len)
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
	own_selection(text, n);
	free(text);
}

static void
port_read(void)
{
	char buf[16384];
	ssize_t n;
	while ((n = read(port, buf, sizeof buf)) > 0) {
		for (ssize_t i = 0; i < n; i++) {
			if (buf[i] == '\n') {
				if (!skipping)
					page_line(in, in_len);
				in_len = 0;
				skipping = false;
			} else if (in_len < MAX_LINE) {
				in[in_len++] = buf[i];
			} else {
				skipping = true;
			}
		}
	}
	if (n == 0) {
		/* The host closed its end (never, from the page): no clipboard any more. */
		fprintf(stderr, "wasmvm-x11-agent: the port was closed\n");
		close(port);
		port = -1;
	}
}

/* A client asks for the page's text (SelectionRequest): it gets it in the target it asked for. */
static void
selection_request(xcb_selection_request_event_t *e)
{
	xcb_selection_notify_event_t n = {
		.response_type = XCB_SELECTION_NOTIFY, .time = e->time, .requestor = e->requestor,
		.selection = e->selection, .target = e->target, .property = XCB_NONE,
	};
	/* (A client from before ICCCM names no property: the target is its name.) */
	xcb_atom_t property = e->property != XCB_NONE ? e->property : e->target;
	if (owned && e->owner == win && e->selection == atoms[CLIPBOARD]) {
		if (e->target == atoms[TARGETS]) {
			xcb_atom_t list[2 + N_TEXT_TARGETS] = { atoms[TARGETS], atoms[TIMESTAMP] };
			for (size_t i = 0; i < N_TEXT_TARGETS; i++)
				list[2 + i] = atoms[text_targets[i]];
			xcb_change_property(conn, XCB_PROP_MODE_REPLACE, e->requestor, property, XCB_ATOM_ATOM, 32,
				2 + N_TEXT_TARGETS, list);
			n.property = property;
		} else if (e->target == atoms[TIMESTAMP]) {
			xcb_change_property(conn, XCB_PROP_MODE_REPLACE, e->requestor, property, XCB_ATOM_INTEGER, 32, 1,
				&owned_time);
			n.property = property;
		} else {
			for (size_t i = 0; i < N_TEXT_TARGETS; i++) {
				if (e->target != atoms[text_targets[i]])
					continue;
				/* In one property (BIG-REQUESTS makes room for MAX_TEXT): no INCR. */
				if (owned_len + 64 > (size_t)xcb_get_maximum_request_length(conn) * 4)
					break;
				xcb_atom_t type = e->target == atoms[TEXT] ? atoms[UTF8_STRING] : e->target;
				xcb_change_property(conn, XCB_PROP_MODE_REPLACE, e->requestor, property, type, 8, owned_len,
					owned);
				n.property = property;
				break;
			}
		}
	}
	xcb_send_event(conn, false, e->requestor, XCB_EVENT_MASK_NO_EVENT, (const char *)&n);
	xcb_flush(conn);
}

/* --- The guest's selection to the page --- */

static void
stop_reading(void)
{
	converting = incr = false;
	free(reading);
	reading = NULL;
	reading_len = 0;
}

static void
convert(xcb_atom_t target, xcb_timestamp_t time)
{
	stop_reading();
	converting = true;
	converting_target = target;
	xcb_convert_selection(conn, win, atoms[CLIPBOARD], target, atoms[PROPERTY], time);
	xcb_flush(conn);
}

static void
done_reading(void)
{
	if (reading && !same_as_last(reading, reading_len)) {
		remember(reading, reading_len);
		send_line('S', NULL, reading, reading_len);
	}
	stop_reading();
}

/* Appends the property's value (deleting it) to the text; false at its end (or on an error). */
static bool
take_property(bool *was_incr)
{
	xcb_get_property_reply_t *r = xcb_get_property_reply(conn,
		xcb_get_property(conn, true, win, atoms[PROPERTY], XCB_GET_PROPERTY_TYPE_ANY, 0, MAX_TEXT / 4 + 1), NULL);
	if (!r)
		return false;
	*was_incr = r->type == atoms[INCR];
	int len = xcb_get_property_value_length(r);
	if (*was_incr || r->format != 8) {
		free(r);
		return *was_incr;
	}
	if (len > 0) {
		size_t take = reading_len + len > MAX_TEXT ? MAX_TEXT - reading_len : (size_t)len;
		char *p = realloc(reading, reading_len + take + 1);
		if (p) {
			reading = p;
			memcpy(reading + reading_len, xcb_get_property_value(r), take);
			reading_len += take;
		}
	} else if (!reading) {
		reading = malloc(1);
	}
	free(r);
	return len > 0;
}

static void
selection_notify(xcb_selection_notify_event_t *e)
{
	if (!converting || e->requestor != win || e->selection != atoms[CLIPBOARD])
		return;
	if (e->property == XCB_NONE) {
		/* Not as UTF-8 text: as Latin-1 then (an old client's), else none. */
		if (converting_target == atoms[UTF8_STRING])
			convert(atoms[STRING], e->time);
		else
			stop_reading();
		return;
	}
	bool was_incr = false;
	take_property(&was_incr);
	if (was_incr) {
		/* (Its deletion asked for the first piece: each comes as a PropertyNotify.) */
		incr = true;
		xcb_flush(conn);
		return;
	}
	done_reading();
}

static void
incr_piece(void)
{
	bool was_incr = false;
	if (!take_property(&was_incr) || reading_len >= MAX_TEXT)
		done_reading();
	xcb_flush(conn);
}

/* --- The desktop is up --- */

static long long started_ms;

static void
send_ready(void)
{
	if (ready_sent)
		return;
	ready_sent = true;
	send_line('R', desktop_name, NULL, 0);
	fprintf(stderr, "wasmvm-x11-agent: the desktop is up, %.1f s after the agent started\n", (now_ms() - started_ms) / 1000.0);
}

/* Asks the window manager to make `w` the active window, with the keyboard (as a pager would: the
 * terminal that started with the session, before the window manager was up, isn't). */
static void
activate(xcb_window_t w)
{
	xcb_client_message_event_t m = {
		.response_type = XCB_CLIENT_MESSAGE, .format = 32, .window = w, .type = atoms[NET_ACTIVE_WINDOW],
		.data.data32 = { 2, XCB_CURRENT_TIME, 0 },
	};
	xcb_send_event(conn, false, root, XCB_EVENT_MASK_SUBSTRUCTURE_REDIRECT | XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY,
		(const char *)&m);
}

/* Whether the window manager manages a window of class ready_class (WM_CLASS's instance or class):
 * the desktop is up then, and that window gets the keyboard, once (after ready_deadline too: on a
 * slow machine the page has been told already, and only a click would give the window the
 * keyboard). */
static void
check_clients(void)
{
	if (activated)
		return;
	xcb_get_property_reply_t *r = xcb_get_property_reply(conn,
		xcb_get_property(conn, false, root, atoms[NET_CLIENT_LIST], XCB_ATOM_WINDOW, 0, 1024), NULL);
	if (!r)
		return;
	xcb_window_t *list = xcb_get_property_value(r);
	int n = xcb_get_property_value_length(r) / 4;
	for (int i = 0; i < n && !activated; i++) {
		xcb_get_property_reply_t *c = xcb_get_property_reply(conn,
			xcb_get_property(conn, false, list[i], XCB_ATOM_WM_CLASS, XCB_ATOM_STRING, 0, 64), NULL);
		if (!c)
			continue;
		/* "instance\0class\0" */
		const char *v = xcb_get_property_value(c);
		int len = xcb_get_property_value_length(c);
		for (int at = 0; at < len;) {
			int end = at;
			while (end < len && v[end])
				end++;
			if (!activated && (size_t)(end - at) == strlen(ready_class) && strncasecmp(v + at, ready_class, end - at) == 0) {
				activate(list[i]);
				activated = true;
				send_ready();
			}
			at = end + 1;
		}
		free(c);
	}
	free(r);
}

/* --- The display's size --- */

static void
output_change(xcb_randr_output_change_t *o)
{
	/* (A change of its mode or CRTC alone, xrandr's own among them, isn't a plug.) */
	size_t i = 0, n = sizeof outputs / sizeof outputs[0];
	while (i < n && outputs[i].output && outputs[i].output != o->output)
		i++;
	if (i < n && outputs[i].output == o->output && outputs[i].connection == o->connection)
		return;
	if (i < n) {
		outputs[i].output = o->output;
		outputs[i].connection = o->connection;
	}
	randr_due = now_ms() + RANDR_DELAY_MS;
}

static void
set_outputs(void)
{
	randr_due = 0;
	pid_t pid = fork();
	if (pid == 0) {
		execlp("xrandr", "xrandr", "--auto", (char *)NULL);
		_exit(127);
	}
}

static void
remember_outputs(void)
{
	xcb_randr_get_screen_resources_current_reply_t *r = xcb_randr_get_screen_resources_current_reply(conn,
		xcb_randr_get_screen_resources_current(conn, root), NULL);
	if (!r)
		return;
	xcb_randr_output_t *list = xcb_randr_get_screen_resources_current_outputs(r);
	int n = xcb_randr_get_screen_resources_current_outputs_length(r);
	for (int i = 0; i < n && i < (int)(sizeof outputs / sizeof outputs[0]); i++) {
		xcb_randr_get_output_info_reply_t *info = xcb_randr_get_output_info_reply(conn,
			xcb_randr_get_output_info(conn, list[i], r->config_timestamp), NULL);
		outputs[i].output = list[i];
		outputs[i].connection = info ? info->connection : XCB_RANDR_CONNECTION_UNKNOWN;
		free(info);
	}
	free(r);
}

/* --- X --- */

static bool
x_connect(void)
{
	/* The session starts this once the server is up; a few tries in case it isn't yet. */
	int screen_number = 0;
	for (int i = 0; i < 50; i++) {
		conn = xcb_connect(NULL, &screen_number);
		if (!xcb_connection_has_error(conn))
			break;
		xcb_disconnect(conn);
		conn = NULL;
		usleep(200000);
	}
	if (!conn)
		return false;
	xcb_screen_iterator_t s = xcb_setup_roots_iterator(xcb_get_setup(conn));
	for (int i = 0; i < screen_number; i++)
		xcb_screen_next(&s);
	root = s.data->root;
	xcb_intern_atom_cookie_t cookies[N_ATOMS];
	for (int i = 0; i < N_ATOMS; i++)
		cookies[i] = xcb_intern_atom(conn, false, strlen(atom_names[i]), atom_names[i]);
	for (int i = 0; i < N_ATOMS; i++) {
		xcb_intern_atom_reply_t *r = xcb_intern_atom_reply(conn, cookies[i], NULL);
		atoms[i] = r ? r->atom : XCB_NONE;
		free(r);
	}
	win = xcb_generate_id(conn);
	uint32_t mask = XCB_EVENT_MASK_PROPERTY_CHANGE;
	xcb_create_window(conn, XCB_COPY_FROM_PARENT, win, root, -10, -10, 1, 1, 0, XCB_WINDOW_CLASS_INPUT_ONLY,
		XCB_COPY_FROM_PARENT, XCB_CW_EVENT_MASK, &mask);
	xcb_change_property(conn, XCB_PROP_MODE_REPLACE, win, XCB_ATOM_WM_NAME, XCB_ATOM_STRING, 8, 16, "wasmvm-x11-agent");
	/* The root's properties: _NET_CLIENT_LIST, for the desktop's being up. */
	xcb_change_window_attributes(conn, root, XCB_CW_EVENT_MASK, &mask);

	const xcb_query_extension_reply_t *x = xcb_get_extension_data(conn, &xcb_xfixes_id);
	if (x && x->present) {
		free(xcb_xfixes_query_version_reply(conn, xcb_xfixes_query_version(conn, 5, 0), NULL));
		xfixes_event = x->first_event;
		xcb_xfixes_select_selection_input(conn, win, atoms[CLIPBOARD],
			XCB_XFIXES_SELECTION_EVENT_MASK_SET_SELECTION_OWNER);
	} else {
		fprintf(stderr, "wasmvm-x11-agent: no XFixes: the guest's copies don't reach the page\n");
	}
	const xcb_query_extension_reply_t *rr = xcb_get_extension_data(conn, &xcb_randr_id);
	if (rr && rr->present) {
		free(xcb_randr_query_version_reply(conn, xcb_randr_query_version(conn, 1, 5), NULL));
		randr_event = rr->first_event;
		randr = true;
		remember_outputs();
		xcb_randr_select_input(conn, root, XCB_RANDR_NOTIFY_MASK_OUTPUT_CHANGE);
	}
	xcb_flush(conn);
	return true;
}

static void
x_event(xcb_generic_event_t *ev)
{
	uint8_t type = ev->response_type & 0x7f;
	if (xfixes_event && type == xfixes_event + XCB_XFIXES_SELECTION_NOTIFY) {
		xcb_xfixes_selection_notify_event_t *e = (xcb_xfixes_selection_notify_event_t *)ev;
		if (e->owner != XCB_NONE && e->owner != win)
			convert(atoms[UTF8_STRING], e->selection_timestamp);
		return;
	}
	if (randr && type == randr_event + XCB_RANDR_NOTIFY) {
		xcb_randr_notify_event_t *e = (xcb_randr_notify_event_t *)ev;
		if (e->subCode == XCB_RANDR_NOTIFY_OUTPUT_CHANGE)
			output_change(&e->u.oc);
		return;
	}
	switch (type) {
	case XCB_SELECTION_REQUEST:
		selection_request((xcb_selection_request_event_t *)ev);
		break;
	case XCB_SELECTION_NOTIFY:
		selection_notify((xcb_selection_notify_event_t *)ev);
		break;
	case XCB_SELECTION_CLEAR: {
		xcb_selection_clear_event_t *e = (xcb_selection_clear_event_t *)ev;
		if (e->selection == atoms[CLIPBOARD]) {
			free(owned);
			owned = NULL;
		}
		break;
	}
	case XCB_PROPERTY_NOTIFY: {
		xcb_property_notify_event_t *e = (xcb_property_notify_event_t *)ev;
		if (e->window == win && e->atom == atoms[PROPERTY] && incr && e->state == XCB_PROPERTY_NEW_VALUE)
			incr_piece();
		else if (e->window == root && e->atom == atoms[NET_CLIENT_LIST])
			check_clients();
		break;
	}
	}
}

int
main(int argc, char *argv[])
{
	int ready_timeout = 60;
	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--ready-class") == 0 && i + 1 < argc)
			ready_class = argv[++i];
		else if (strcmp(argv[i], "--ready-timeout") == 0 && i + 1 < argc)
			ready_timeout = atoi(argv[++i]);
		else if (strcmp(argv[i], "--name") == 0 && i + 1 < argc)
			desktop_name = argv[++i];
		else {
			fprintf(stderr, "usage: wasmvm-x11-agent [--ready-class <WM_CLASS>] [--ready-timeout <s>] [--name <desktop>]\n");
			return 2;
		}
	}
	/* (A client that closes its end of the port: a failed write, not a SIGPIPE; xrandr's exit
	 * needs no wait.) */
	signal(SIGPIPE, SIG_IGN);
	signal(SIGCHLD, SIG_IGN);
	if (!x_connect()) {
		fprintf(stderr, "wasmvm-x11-agent: no X server (DISPLAY=%s)\n", getenv("DISPLAY") ? getenv("DISPLAY") : "");
		return 1;
	}
	port = open_port();
	if (port < 0)
		fprintf(stderr, "wasmvm-x11-agent: no virtio port named " PORT_NAME ": no clipboard sharing\n");
	else if (!(in = malloc(MAX_LINE)))
		return 1;
	else
		fprintf(stderr, "wasmvm-x11-agent: sharing the clipboard with the page over " PORT_NAME "\n");
	started_ms = now_ms();
	ready_deadline = started_ms + (long long)ready_timeout * 1000;
	check_clients();
	xcb_flush(conn);

	for (;;) {
		struct pollfd fds[2] = { { .fd = xcb_get_file_descriptor(conn), .events = POLLIN },
			{ .fd = port, .events = POLLIN | (out_len > 0 ? POLLOUT : 0) } };
		long long now = now_ms();
		long long due = ready_sent ? 0 : ready_deadline;
		if (randr_due && (!due || randr_due < due))
			due = randr_due;
		int timeout = due ? (due > now ? (int)(due - now) : 0) : -1;
		if (poll(fds, port >= 0 ? 2 : 1, timeout) < 0 && errno != EINTR)
			return 1;
		now = now_ms();
		if (!ready_sent && now >= ready_deadline)
			send_ready();
		if (randr_due && now >= randr_due)
			set_outputs();
		if (port >= 0 && (fds[1].revents & POLLOUT))
			port_flush();
		if (port >= 0 && (fds[1].revents & (POLLIN | POLLHUP)))
			port_read();
		xcb_generic_event_t *ev;
		while ((ev = xcb_poll_for_event(conn))) {
			x_event(ev);
			free(ev);
		}
		if (xcb_connection_has_error(conn)) {
			/* The X server is gone: the session ended. */
			return 0;
		}
		xcb_flush(conn);
	}
}
