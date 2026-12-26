//! The boot configurations the direct loader understands, parsed into the same entries: a
//! title, a kernel, initrds and a command line.
//!
//! - extlinux.conf (syslinux, U-Boot's distro boot): LABEL, MENU LABEL, KERNEL/LINUX, INITRD
//!   (comma-separated), APPEND (its initrd= too), DEFAULT and MENU DEFAULT. Relative paths are
//!   relative to the file's directory.
//! - Boot Loader Specification entries (`/loader/entries/*.conf`): title, version, linux (or
//!   uki), initrd, options, sort-key, architecture; and the unified kernel images systemd-boot
//!   lists with them. Sorted the way it does, with loader.conf's default; entries that used up
//!   their boot attempts (`name+0-3.conf`) go last.
//! - grub.cfg, as grub-mkconfig writes it (Debian, Ubuntu): menuentry and submenu, linux and
//!   initrd (and their 16/efi forms), `set root=`, search (--fs-uuid, --label, --file and the
//!   search.* forms) and `set default=`. `configfile` and `source` are followed, so that the few
//!   lines on an EFI system partition lead to the configuration they are about. Variables are
//!   expanded; conditions aren't evaluated but for "is this text empty" and "did that `regexp`
//!   match", of a text that is empty here (else all branches run, in order, each with the variables
//!   from before the `if`), functions are skipped. Not a GRUB shell.

const std = @import("std");
pub const FileError = @import("disk.zig").Error || error{Unsupported};

/// Where an entry's files are: a partition GRUB names (`hd0,gpt1`: its number), or a
/// filesystem found by UUID, label or a file on it. Null in `Entry.device`: where the
/// configuration is.
pub const Device = union(enum) {
    partition: u32,
    fs_uuid: []const u8,
    label: []const u8,
    file: []const u8,
};

pub const Entry = struct {
    title: []const u8,
    /// extlinux/grub: the label or id; BLS: the file name without .conf.
    id: []const u8 = "",
    kernel: []const u8 = "",
    initrds: []const []const u8 = &.{},
    cmdline: []const u8 = "",
    device: ?Device = null,
    /// BLS: the directory it was in.
    dir: []const u8 = "",
    /// grub: its place in the menu ("0", "1>2").
    path: []const u8 = "",
};

pub const Config = struct {
    entries: []Entry,
    default: usize = 0,
    /// grub: the file with the first entry, if the configuration led to others.
    origin: ?Place = null,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

/// Joins `dir` and a relative `path` (extlinux paths are relative to the file's directory).
fn resolve(gpa: std.mem.Allocator, dir: []const u8, path: []const u8) ![]const u8 {
    if (path.len > 0 and path[0] == '/') return path;
    return std.mem.concat(gpa, u8, &.{ std.mem.trimEnd(u8, dir, "/"), "/", path });
}

// extlinux.conf

/// Parses an extlinux.conf found in directory `dir` (absolute, on its filesystem).
pub fn extlinux(gpa: std.mem.Allocator, text: []const u8, dir: []const u8) !Config {
    var entries: std.ArrayList(Entry) = .empty;
    var default_label: ?[]const u8 = null;
    var default_index: ?usize = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const space = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        const key = line[0..space];
        const value = std.mem.trim(u8, line[space..], " \t");
        const eql = std.ascii.eqlIgnoreCase;
        if (eql(key, "default") or eql(key, "ontimeout")) {
            if (default_label == null or eql(key, "default")) default_label = value;
        } else if (eql(key, "label")) {
            try entries.append(gpa, .{ .title = value, .id = value });
        } else if (entries.items.len == 0) {
            continue;
        } else {
            const e = &entries.items[entries.items.len - 1];
            if (eql(key, "menu")) {
                const sub_space = std.mem.indexOfAny(u8, value, " \t") orelse value.len;
                const sub = value[0..sub_space];
                if (eql(sub, "label")) e.title = std.mem.trim(u8, value[sub_space..], " \t");
                if (eql(sub, "default")) default_index = entries.items.len - 1;
            } else if (eql(key, "kernel") or eql(key, "linux")) {
                e.kernel = try resolve(gpa, dir, value);
            } else if (eql(key, "initrd")) {
                e.initrds = try splitPaths(gpa, value, dir);
            } else if (eql(key, "append")) {
                // initrd= in APPEND is syslinux's, not the kernel's.
                var args: std.ArrayList(u8) = .empty;
                var words = std.mem.tokenizeAny(u8, value, " \t");
                while (words.next()) |w| {
                    if (std.mem.startsWith(u8, w, "initrd=")) {
                        if (e.initrds.len == 0) e.initrds = try splitPaths(gpa, w["initrd=".len..], dir);
                        continue;
                    }
                    if (args.items.len > 0) try args.append(gpa, ' ');
                    try args.appendSlice(gpa, w);
                }
                e.cmdline = args.items;
            }
        }
    }
    var config: Config = .{ .entries = entries.items };
    if (default_index) |i| {
        config.default = i;
    } else if (default_label) |label| {
        for (entries.items, 0..) |e, i| if (std.mem.eql(u8, e.id, label)) {
            config.default = i;
            break;
        };
    }
    return config;
}

fn splitPaths(gpa: std.mem.Allocator, value: []const u8, dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, value, ", \t");
    while (it.next()) |p| try out.append(gpa, try resolve(gpa, dir, p));
    return out.items;
}

// Boot Loader Specification entries

/// An entry of systemd-boot's menu: a file in loader/entries (type 1), or a unified kernel image
/// in EFI/Linux (type 2).
pub const BlsFile = struct {
    /// Without the directory.
    name: []const u8,
    /// The entry file's contents.
    text: []const u8 = "",
    /// A unified kernel image: its path and its kernel's version (or "").
    uki: ?struct { path: []const u8, version: []const u8 } = null,
    /// Where it is (`Entry.device`, `Entry.dir`).
    device: ?Device = null,
    dir: []const u8 = "",
};

/// Takes the boot counter off an entry's name (without its suffix): `name+<tries left>` or
/// `name+<tries left>-<tries done>`. Returns the name, and whether no tries are left.
fn uncounted(name: []const u8) struct { []const u8, bool } {
    const plus = std.mem.lastIndexOfScalar(u8, name, '+') orelse return .{ name, false };
    const counter = name[plus + 1 ..];
    const dash = std.mem.indexOfScalar(u8, counter, '-') orelse counter.len;
    const left = counter[0..dash];
    const done = if (dash < counter.len) counter[dash + 1 ..] else "0";
    for ([_][]const u8{ left, done }) |digits| {
        if (digits.len == 0) return .{ name, false };
        for (digits) |c| if (!std.ascii.isDigit(c)) return .{ name, false };
    }
    return .{ name[0..plus], std.mem.allEqual(u8, left, '0') };
}

/// Parses BLS entry files, with the unified kernel images next to them, and loader.conf (empty if
/// none).
pub fn bls(gpa: std.mem.Allocator, files: []const BlsFile, loader_conf: []const u8) !Config {
    const Parsed = struct { entry: Entry, version: []const u8 = "", sort_key: []const u8 = "", machine_id: []const u8 = "", bad: bool };
    var parsed: std.ArrayList(Parsed) = .empty;
    for (files) |f| {
        if (f.uki) |u| {
            const name, const bad = uncounted(f.name[0 .. f.name.len - @min(f.name.len, ".efi".len)]);
            try parsed.append(gpa, .{ .bad = bad, .entry = .{
                .title = if (u.version.len == 0 or std.mem.indexOf(u8, name, u.version) != null) name else try std.fmt.allocPrint(gpa, "{s} ({s})", .{ name, u.version }),
                .id = try std.mem.concat(gpa, u8, &.{ name, ".efi" }),
                .kernel = u.path,
                .device = f.device,
                .dir = f.dir,
            } });
            continue;
        }
        if (!std.mem.endsWith(u8, f.name, ".conf")) continue;
        const id, const bad = uncounted(f.name[0 .. f.name.len - ".conf".len]);
        var p: Parsed = .{ .entry = .{ .title = id, .id = id, .device = f.device, .dir = f.dir }, .bad = bad };
        var other_arch = false;
        var initrds: std.ArrayList([]const u8) = .empty;
        var options: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, f.text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const space = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
            const key = line[0..space];
            const value = std.mem.trim(u8, line[space..], " \t");
            if (std.mem.eql(u8, key, "title")) {
                p.entry.title = value;
            } else if (std.mem.eql(u8, key, "version")) {
                p.version = value;
            } else if (std.mem.eql(u8, key, "sort-key")) {
                p.sort_key = value;
            } else if (std.mem.eql(u8, key, "machine-id")) {
                p.machine_id = value;
            } else if (std.mem.eql(u8, key, "linux") or std.mem.eql(u8, key, "uki")) {
                p.entry.kernel = value;
            } else if (std.mem.eql(u8, key, "architecture")) {
                other_arch = !std.ascii.eqlIgnoreCase(value, "aa64") and !std.ascii.eqlIgnoreCase(value, "arm64");
            } else if (std.mem.eql(u8, key, "initrd")) {
                var words = std.mem.tokenizeAny(u8, value, " \t");
                while (words.next()) |w| try initrds.append(gpa, w);
            } else if (std.mem.eql(u8, key, "options")) {
                if (options.items.len > 0) try options.append(gpa, ' ');
                try options.appendSlice(gpa, value);
            }
        }
        if (p.entry.kernel.len == 0 or other_arch) continue; // an EFI program, or broken
        p.entry.initrds = initrds.items;
        p.entry.cmdline = options.items;
        try parsed.append(gpa, p);
    }
    // systemd-boot's order: entries with a sort-key first, by it, then machine-id, then version
    // (newest first); the others by their id, newest version first.
    std.mem.sort(Parsed, parsed.items, {}, struct {
        fn lt(_: void, a: Parsed, b: Parsed) bool {
            if (a.bad != b.bad) return b.bad;
            const ak = a.sort_key.len > 0;
            const bk = b.sort_key.len > 0;
            if (ak != bk) return ak;
            if (ak) {
                if (!std.mem.eql(u8, a.sort_key, b.sort_key)) return std.mem.lessThan(u8, a.sort_key, b.sort_key);
                if (!std.mem.eql(u8, a.machine_id, b.machine_id)) return std.mem.lessThan(u8, a.machine_id, b.machine_id);
                const v = versionOrder(a.version, b.version);
                if (v != .eq) return v == .gt;
            }
            return versionOrder(a.entry.id, b.entry.id) == .gt;
        }
    }.lt);
    var entries = try gpa.alloc(Entry, parsed.items.len);
    for (parsed.items, 0..) |p, i| entries[i] = p.entry;
    var config: Config = .{ .entries = entries };
    var it = std.mem.splitScalar(u8, loader_conf, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "default") or line.len == "default".len or !isSpace(line["default".len])) continue;
        const pattern = std.mem.trim(u8, line["default".len..], " \t");
        const want = if (std.mem.endsWith(u8, pattern, ".conf")) pattern[0 .. pattern.len - 5] else pattern;
        // (*.conf doesn't mean the unified kernel images.)
        for (entries, 0..) |e, i| if (glob(want, e.id) and (want.len == pattern.len or !std.mem.endsWith(u8, e.id, ".efi"))) {
            config.default = i;
            break;
        };
    }
    return config;
}

/// `*` and `?` globbing (loader.conf's default).
fn glob(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    // The last * and how much of the name it takes: more, if what follows doesn't match.
    var star: ?usize = null;
    var taken: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            taken = n;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n]))) {
            p += 1;
            n += 1;
        } else if (star) |s| {
            taken += 1;
            p = s + 1;
            n = taken;
        } else return false;
    }
    return std.mem.allEqual(u8, pattern[p..], '*');
}

/// Compares versions the way strverscmp-like sorts do: runs of digits as numbers, the rest
/// byte by byte.
pub fn versionOrder(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            const si = i;
            const sj = j;
            while (i < a.len and std.ascii.isDigit(a[i])) i += 1;
            while (j < b.len and std.ascii.isDigit(b[j])) j += 1;
            const x = std.mem.trimStart(u8, a[si..i], "0");
            const y = std.mem.trimStart(u8, b[sj..j], "0");
            if (x.len != y.len) return std.math.order(x.len, y.len);
            const o = std.mem.order(u8, x, y);
            if (o != .eq) return o;
        } else {
            if (a[i] != b[j]) return std.math.order(a[i], b[j]);
            i += 1;
            j += 1;
        }
    }
    return std.math.order(a.len - i, b.len - j);
}

// grub.cfg

/// How `configfile` and `source` read a file: null if there is none. A null device is where the
/// configuration parsed is.
pub const Files = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, device: ?Device, path: []const u8) FileError!?[]const u8,
};

/// A file: `Entry.device`'s meaning of a device.
pub const Place = struct { device: ?Device = null, path: []const u8 };

/// Files a configuration may lead to.
const max_files = 16;

const Grub = struct {
    gpa: std.mem.Allocator,
    files: ?Files = null,
    /// The files read so far, the one being read, and the one the first entry is in.
    seen: std.ArrayList([]const u8) = .empty,
    place: Place,
    origin: ?Place = null,
    /// A `configfile` brought its menu: the rest of the files that led to it doesn't count.
    done: bool = false,
    vars: Vars = .empty,
    /// Whether the last command is known to have failed: `$?` is 1 then.
    failed: bool = false,
    /// The open `if`s.
    ifs: std.ArrayList(If) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    default: []const u8 = "",
    /// The menu entry being read, and the submenu path to it.
    current: ?*Entry = null,
    entry_device: ?Device = null,
    global_device: ?Device = null,
    menu: std.ArrayList(u32) = .empty,
    /// Items so far at each menu level.
    counts: std.ArrayList(u32) = .empty,
    /// What each open brace is.
    blocks: std.ArrayList(enum { entry, submenu, function, other }) = .empty,

    const Vars = std.StringHashMapUnmanaged([]const u8);
    /// An `if`: the variables before it, and those its branches so far have set. `taken`: a
    /// branch's condition is known to be true, so the ones after it are skipped, as is one
    /// whose condition is known to be false (`skip`).
    const If = struct { before: Vars, set: Vars = .empty, taken: bool, skip: bool };

    /// Runs the lines of the configuration at `place`.
    fn run(g: *Grub, text: []const u8, place: Place) FileError!void {
        const outer = g.place;
        g.place = place;
        defer g.place = outer;
        var key: std.ArrayList(u8) = .empty;
        if (place.device) |d| try key.print(g.gpa, "({s})", .{try deviceName(g.gpa, d)});
        try key.appendSlice(g.gpa, place.path);
        try g.seen.append(g.gpa, key.items);
        const outer_directory = g.vars.get("config_directory");
        const directory = key.items[0 .. std.mem.lastIndexOfScalar(u8, key.items, '/') orelse 0];
        try g.vars.put(g.gpa, "config_directory", directory);
        // (Where GRUB itself was told to look: the first configuration's directory.)
        if (g.seen.items.len == 1) try g.vars.put(g.gpa, "prefix", directory);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var pending: std.ArrayList(u8) = .empty;
        while (lines.next()) |raw| {
            if (g.done) return;
            // A backslash at the end joins the next line.
            if (std.mem.endsWith(u8, std.mem.trimEnd(u8, raw, "\r"), "\\")) {
                const l = std.mem.trimEnd(u8, raw, "\r");
                try pending.appendSlice(g.gpa, l[0 .. l.len - 1]);
                continue;
            }
            try pending.appendSlice(g.gpa, raw);
            const line = try pending.toOwnedSlice(g.gpa);
            const ws = try g.words(line);
            // Commands are separated by ; and braces.
            var start: usize = 0;
            for (ws, 0..) |w, k| {
                if (std.mem.eql(u8, w, ";")) {
                    try g.command(ws[start..k]);
                    start = k + 1;
                } else if (std.mem.eql(u8, w, "{")) {
                    // The brace belongs to the command it opens.
                    try g.command(ws[start .. k + 1]);
                    start = k + 1;
                } else if (std.mem.eql(u8, w, "}")) {
                    try g.command(ws[start..k]);
                    try g.command(ws[k .. k + 1]);
                    start = k + 1;
                }
            }
            try g.command(ws[start..]);
        }
        if (outer_directory) |v| try g.vars.put(g.gpa, "config_directory", v);
    }

    /// Runs the configuration at `path`, if there is one and it hasn't run. Returns whether it
    /// has entries.
    fn include(g: *Grub, path: []const u8) FileError!bool {
        const files = g.files orelse return false;
        const path_device, const rest = grubPath(path);
        if (rest.len == 0 or rest[0] != '/') return false;
        const place: Place = .{ .device = path_device orelse g.global_device, .path = rest };
        var key: std.ArrayList(u8) = .empty;
        if (place.device) |d| try key.print(g.gpa, "({s})", .{try deviceName(g.gpa, d)});
        try key.appendSlice(g.gpa, rest);
        for (g.seen.items) |s| if (std.mem.eql(u8, s, key.items)) return false;
        if (g.seen.items.len == max_files) return false;
        const text = try files.readFn(files.ctx, place.device, rest) orelse return false;
        const before = g.entries.items.len;
        try g.run(text, place);
        return g.entries.items.len > before;
    }

    /// Whether what follows an `if` or `elif` is a condition known to be false: `[ $? = 0 ]` after a
    /// `regexp` that didn't match. (Ubuntu's media have options for a make of PCs that way.)
    fn isFalse(condition: []const []const u8) bool {
        return condition.len == 5 and std.mem.eql(u8, condition[0], "[") and std.mem.eql(u8, condition[1], "1") and
            std.mem.eql(u8, condition[2], "=") and std.mem.eql(u8, condition[3], "0");
    }

    /// Whether it is one known to be true: `[ text ]` or `[ -n text ]` with some text.
    fn isTrue(condition: []const []const u8) bool {
        if (condition.len < 3 or !std.mem.eql(u8, condition[0], "[") or !std.mem.eql(u8, condition[condition.len - 1], "]")) return false;
        const text = if (condition.len == 4 and std.mem.eql(u8, condition[1], "-n")) condition[2] else if (condition.len == 3) condition[1] else return false;
        return text.len > 0;
    }

    fn skipping(g: *const Grub) bool {
        return g.ifs.items.len > 0 and g.ifs.items[g.ifs.items.len - 1].skip;
    }

    /// The next branch of the innermost `if`, or its end.
    fn branch(g: *Grub, end: bool) !void {
        if (g.ifs.items.len == 0) return;
        const f = &g.ifs.items[g.ifs.items.len - 1];
        f.skip = f.taken;
        var it = g.vars.iterator();
        while (it.next()) |v| {
            const old = f.before.get(v.key_ptr.*);
            if (old == null or !std.mem.eql(u8, old.?, v.value_ptr.*)) try f.set.put(g.gpa, v.key_ptr.*, v.value_ptr.*);
        }
        g.vars = try f.before.clone(g.gpa);
        if (!end) return;
        it = f.set.iterator();
        while (it.next()) |v| try g.vars.put(g.gpa, v.key_ptr.*, v.value_ptr.*);
        _ = g.ifs.pop();
    }

    /// Whether a regular expression begins with a character that has to be there.
    fn isLiteral(regex: []const u8) bool {
        return regex.len > 0 and std.ascii.isAlphanumeric(regex[0]) and
            (regex.len == 1 or std.mem.indexOfScalar(u8, "*?{", regex[1]) == null) and std.mem.indexOfScalar(u8, regex, '|') == null;
    }

    /// Splits a line into words, expanding variables and removing quotes. Unquoted `;`, `{` and
    /// `}` are words of their own.
    fn words(g: *Grub, line: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var word: std.ArrayList(u8) = .empty;
        var in_word = false;
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (isSpace(c)) {
                if (in_word) try out.append(g.gpa, try word.toOwnedSlice(g.gpa));
                in_word = false;
                i += 1;
            } else if (c == '#' and !in_word) {
                break;
            } else if ((c == ';' or c == '{' or c == '}') and !in_word) {
                try out.append(g.gpa, line[i .. i + 1]);
                i += 1;
            } else if (c == ';') {
                try out.append(g.gpa, try word.toOwnedSlice(g.gpa));
                in_word = false;
                try out.append(g.gpa, line[i .. i + 1]);
                i += 1;
            } else if (c == '\'') {
                in_word = true;
                const end = std.mem.indexOfScalarPos(u8, line, i + 1, '\'') orelse line.len;
                try word.appendSlice(g.gpa, line[i + 1 .. end]);
                i = @min(end + 1, line.len);
            } else if (c == '"') {
                in_word = true;
                i += 1;
                while (i < line.len and line[i] != '"') {
                    if (line[i] == '\\' and i + 1 < line.len and std.mem.indexOfScalar(u8, "\"\\$", line[i + 1]) != null) {
                        try word.append(g.gpa, line[i + 1]);
                        i += 2;
                    } else if (line[i] == '$') {
                        i = try g.expand(line, i, &word);
                    } else {
                        try word.append(g.gpa, line[i]);
                        i += 1;
                    }
                }
                i += 1;
            } else if (c == '\\' and i + 1 < line.len) {
                in_word = true;
                try word.append(g.gpa, line[i + 1]);
                i += 2;
            } else if (c == '$') {
                in_word = true;
                i = try g.expand(line, i, &word);
            } else {
                in_word = true;
                try word.append(g.gpa, c);
                i += 1;
            }
        }
        if (in_word) try out.append(g.gpa, try word.toOwnedSlice(g.gpa));
        return out.items;
    }

    /// Appends the value of the variable at `line[i]` ($name or ${name}); returns where it ends.
    fn expand(g: *Grub, line: []const u8, i: usize, word: *std.ArrayList(u8)) !usize {
        var start = i + 1;
        var end = start;
        if (g.failed and start < line.len and line[start] == '?') {
            try word.append(g.gpa, '1');
            return start + 1;
        }
        if (start < line.len and line[start] == '{') {
            start += 1;
            end = std.mem.indexOfScalarPos(u8, line, start, '}') orelse line.len;
            if (g.vars.get(line[start..end])) |v| try word.appendSlice(g.gpa, v);
            return @min(end + 1, line.len);
        }
        while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_')) end += 1;
        if (end == start) {
            try word.append(g.gpa, '$');
            return start;
        }
        if (g.vars.get(line[start..end])) |v| try word.appendSlice(g.gpa, v);
        return end;
    }

    fn inFunction(g: *const Grub) bool {
        for (g.blocks.items) |b| if (b == .function) return true;
        return false;
    }

    fn command(g: *Grub, words_: []const []const u8) FileError!void {
        const eql = std.mem.eql;
        var args = words_;
        // The words of an `if` before a command.
        while (args.len > 0 and !g.inFunction()) : (args = args[1..]) {
            if (eql(u8, args[0], "if")) {
                const skip = g.skipping();
                try g.ifs.append(g.gpa, .{ .before = try g.vars.clone(g.gpa), .taken = skip or isTrue(args[1..]), .skip = skip or isFalse(args[1..]) });
            } else if (eql(u8, args[0], "elif") or eql(u8, args[0], "else")) {
                try g.branch(false);
                if (g.ifs.items.len > 0) {
                    const f = &g.ifs.items[g.ifs.items.len - 1];
                    if (isTrue(args[1..])) f.taken = true;
                    if (isFalse(args[1..])) f.skip = true;
                }
            } else if (eql(u8, args[0], "fi")) {
                try g.branch(true);
            } else if (!eql(u8, args[0], "then")) break;
        }
        if (args.len == 0 or g.done or g.skipping()) return;
        const cmd = args[0];
        g.failed = eql(u8, cmd, "regexp") and args.len > 2 and args[args.len - 1].len == 0 and isLiteral(args[args.len - 2]);
        if (eql(u8, cmd, "}")) {
            const b = g.blocks.pop() orelse return;
            switch (b) {
                .entry => {
                    g.current = null;
                    g.entry_device = null;
                },
                .submenu => {
                    _ = g.menu.pop();
                    _ = g.counts.pop();
                },
                else => {},
            }
            return;
        }
        const opens = eql(u8, args[args.len - 1], "{");
        if (g.inFunction()) {
            if (opens) try g.blocks.append(g.gpa, .other);
            return;
        }
        if (eql(u8, cmd, "function")) {
            if (opens) try g.blocks.append(g.gpa, .function);
        } else if (eql(u8, cmd, "menuentry") or eql(u8, cmd, "submenu")) {
            const level = g.counts.items.len - 1;
            const index = g.counts.items[level];
            g.counts.items[level] += 1;
            var path: std.ArrayList(u8) = .empty;
            for (g.menu.items) |m| try path.print(g.gpa, "{d}>", .{m});
            try path.print(g.gpa, "{d}", .{index});
            // The title is the first argument that isn't an option or its value; the id comes after
            // --id, else after the title.
            var title: ?[]const u8 = null;
            var id: []const u8 = "";
            var k: usize = 1;
            while (k < args.len and !eql(u8, args[k], "{")) : (k += 1) {
                const a = args[k];
                if (eql(u8, a, "--id")) {
                    if (k + 1 < args.len) id = args[k + 1];
                    k += 1;
                } else if (eql(u8, a, "--class") or eql(u8, a, "--users") or eql(u8, a, "--hotkey")) {
                    k += 1;
                } else if (std.mem.startsWith(u8, a, "--")) {
                    continue;
                } else if (title == null) {
                    title = a;
                } else if (id.len == 0) {
                    id = a;
                }
            }
            if (eql(u8, cmd, "submenu")) {
                try g.blocks.append(g.gpa, .submenu);
                try g.menu.append(g.gpa, index);
                try g.counts.append(g.gpa, 0);
            } else {
                try g.blocks.append(g.gpa, .entry);
                const e = try g.entries.addOne(g.gpa);
                e.* = .{ .title = title orelse "", .id = id, .path = path.items, .device = g.global_device };
                g.current = e;
            }
        } else if (opens) {
            try g.blocks.append(g.gpa, .other);
        } else if ((eql(u8, cmd, "set") and args.len > 1) or isAssignment(cmd)) {
            const assignment = if (eql(u8, cmd, "set")) args[1] else cmd;
            const eq = std.mem.indexOfScalar(u8, assignment, '=') orelse return;
            const name = assignment[0..eq];
            const value = assignment[eq + 1 ..];
            try g.vars.put(g.gpa, name, value);
            if (eql(u8, name, "root")) try g.setRoot(value);
            if (eql(u8, name, "default") and g.current == null and value.len > 0) g.default = value;
        } else if (eql(u8, cmd, "search") or std.mem.startsWith(u8, cmd, "search.")) {
            try g.search(args);
        } else if (g.current) |e| {
            if (eql(u8, cmd, "linux") or eql(u8, cmd, "linux16") or eql(u8, cmd, "linuxefi")) {
                if (args.len < 2) return;
                e.kernel = args[1];
                // (GRUB drops a variable without a value; here it's an empty word.)
                var cmdline: std.ArrayList(u8) = .empty;
                for (args[2..]) |a| if (a.len > 0) try cmdline.print(g.gpa, "{s}{s}", .{ if (cmdline.items.len > 0) " " else "", a });
                e.cmdline = cmdline.items;
                e.device = g.entry_device orelse g.global_device orelse g.place.device;
                if (g.origin == null) g.origin = g.place;
            } else if (eql(u8, cmd, "initrd") or eql(u8, cmd, "initrd16") or eql(u8, cmd, "initrdefi")) {
                e.initrds = try g.gpa.dupe([]const u8, args[1..]);
            }
        } else if ((eql(u8, cmd, "source") or eql(u8, cmd, ".")) and args.len > 1) {
            _ = try g.include(args[1]);
        } else if (eql(u8, cmd, "configfile") and args.len > 1 and g.menu.items.len == 0) {
            // (Not one that a submenu opens.)
            if (try g.include(args[1])) g.done = true;
        }
    }

    /// `name=value`, as good as `set name=value`.
    fn isAssignment(word: []const u8) bool {
        const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
        for (word[0..eq]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
        return eq > 0;
    }

    fn setDevice(g: *Grub, d: ?Device) void {
        if (g.current != null) g.entry_device = d else g.global_device = d;
    }

    /// `set root=hd0,gpt1` (or msdos1, or (hd0,1)).
    fn setRoot(g: *Grub, value: []const u8) !void {
        g.setDevice(deviceOf(value));
    }

    fn search(g: *Grub, args: []const []const u8) !void {
        const eql = std.mem.eql;
        var kind: enum { file, fs_uuid, label } = .file;
        var variable: []const u8 = "root";
        var value: ?[]const u8 = null;
        var positional: std.ArrayList([]const u8) = .empty;
        if (eql(u8, args[0], "search.fs_uuid")) kind = .fs_uuid;
        if (eql(u8, args[0], "search.fs_label")) kind = .label;
        var k: usize = 1;
        while (k < args.len) : (k += 1) {
            const a = args[k];
            if (eql(u8, a, "--fs-uuid") or eql(u8, a, "-u")) {
                kind = .fs_uuid;
            } else if (eql(u8, a, "--label") or eql(u8, a, "-l")) {
                kind = .label;
            } else if (eql(u8, a, "--file") or eql(u8, a, "-f")) {
                kind = .file;
            } else if (std.mem.startsWith(u8, a, "--set=")) {
                variable = a["--set=".len..];
            } else if ((eql(u8, a, "--set") or eql(u8, a, "-s")) and k + 1 < args.len and !std.mem.startsWith(u8, args[k + 1], "-")) {
                k += 1;
                variable = args[k];
            } else if (std.mem.startsWith(u8, a, "-")) {
                continue; // --no-floppy, --hint...
            } else {
                try positional.append(g.gpa, a);
            }
        }
        // (`--set` without a variable, followed by what to search for.)
        if (positional.items.len == 0 and !eql(u8, variable, "root")) {
            try positional.append(g.gpa, variable);
            variable = "root";
        }
        if (positional.items.len == 0) return;
        value = positional.items[0];
        // search.fs_uuid <uuid> [variable]
        if (std.mem.startsWith(u8, args[0], "search.") and positional.items.len > 1) variable = positional.items[1];
        if (value.?.len == 0) return;
        const device: Device = switch (kind) {
            .fs_uuid => .{ .fs_uuid = value.? },
            .label => .{ .label = value.? },
            .file => .{ .file = value.? },
        };
        try g.vars.put(g.gpa, variable, try deviceName(g.gpa, device));
        if (eql(u8, variable, "root")) g.setDevice(device);
    }
};

/// What `search` puts in its variable: GRUB's name of the partition isn't known here, so names of
/// our own that `deviceOf` understands.
fn deviceName(gpa: std.mem.Allocator, d: Device) ![]const u8 {
    return switch (d) {
        .partition => |n| std.fmt.allocPrint(gpa, "hd0,gpt{d}", .{n}),
        inline else => |s, tag| std.mem.concat(gpa, u8, &.{ @tagName(tag), ":", s }),
    };
}

/// The device a name means: `hd0,gpt1`, `(hd0,msdos2)`, `hd0,1` (the partition's number), or one
/// of `deviceName`'s.
fn deviceOf(name: []const u8) ?Device {
    const s = std.mem.trim(u8, name, "()");
    if (std.mem.indexOfScalar(u8, s, ':')) |colon| {
        const rest = s[colon + 1 ..];
        if (std.mem.eql(u8, s[0..colon], "fs_uuid")) return .{ .fs_uuid = rest };
        if (std.mem.eql(u8, s[0..colon], "label")) return .{ .label = rest };
        if (std.mem.eql(u8, s[0..colon], "file")) return .{ .file = rest };
    }
    const comma = std.mem.lastIndexOfScalar(u8, s, ',') orelse return null;
    var p = s[comma + 1 ..];
    for ([_][]const u8{ "gpt", "msdos" }) |prefix| {
        if (std.mem.startsWith(u8, p, prefix)) p = p[prefix.len..];
    }
    const n = std.fmt.parseInt(u32, p, 10) catch return null;
    return .{ .partition = n };
}

/// Splits a GRUB path into its device, if it names one, and the path: `(hd0,gpt2)/vmlinuz`.
pub fn grubPath(path: []const u8) struct { ?Device, []const u8 } {
    if (path.len == 0 or path[0] != '(') return .{ null, path };
    const close = std.mem.indexOfScalar(u8, path, ')') orelse return .{ null, path };
    return .{ deviceOf(path[0 .. close + 1]), path[close + 1 ..] };
}

/// Parses the grub.cfg at `path`, with those it leads to if `files` reads them.
pub fn grub(gpa: std.mem.Allocator, text: []const u8, path: []const u8, files: ?Files) FileError!Config {
    var g: Grub = .{ .gpa = gpa, .files = files, .place = .{ .path = path } };
    try g.counts.append(gpa, 0);
    try g.run(text, g.place);
    var entries: std.ArrayList(Entry) = .empty;
    for (g.entries.items) |e| if (e.kernel.len > 0) try entries.append(gpa, e);
    var config: Config = .{ .entries = entries.items, .origin = g.origin };
    if (g.default.len > 0) {
        for (entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, g.default) or std.mem.eql(u8, e.id, g.default) or std.mem.eql(u8, e.title, g.default)) {
                config.default = i;
                break;
            }
        }
    }
    return config;
}

/// Picks an entry: "" the default, a number its index (in the order listed), else the one with
/// that title or id, else the first whose title contains the text.
pub fn select(config: Config, selector: []const u8) ?usize {
    if (config.entries.len == 0) return null;
    if (selector.len == 0) return config.default;
    if (std.fmt.parseInt(usize, selector, 10)) |n| {
        return if (n < config.entries.len) n else null;
    } else |_| {}
    for (config.entries, 0..) |e, i| if (std.mem.eql(u8, e.title, selector) or std.mem.eql(u8, e.id, selector)) return i;
    for (config.entries, 0..) |e, i| if (std.mem.indexOf(u8, e.title, selector) != null) return i;
    return null;
}

const testing = std.testing;

test extlinux {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try extlinux(arena,
        \\# generated
        \\DEFAULT l1
        \\TIMEOUT 30
        \\MENU TITLE Boot
        \\LABEL l0
        \\  MENU LABEL Old kernel
        \\  LINUX ../vmlinuz-old
        \\  APPEND root=/dev/vda2 initrd=/initrd-old,/extra ro
        \\LABEL l1
        \\  MENU LABEL Linux 6.12
        \\  KERNEL /boot/vmlinuz
        \\  INITRD /boot/initrd.img
        \\  FDTDIR /dtbs
        \\  append root=UUID=1234 rw quiet
    , "/boot/extlinux");
    try testing.expectEqual(2, c.entries.len);
    try testing.expectEqual(1, c.default);
    try testing.expectEqualStrings("Old kernel", c.entries[0].title);
    try testing.expectEqualStrings("/boot/extlinux/../vmlinuz-old", c.entries[0].kernel);
    try testing.expectEqualStrings("root=/dev/vda2 ro", c.entries[0].cmdline);
    try testing.expectEqual(2, c.entries[0].initrds.len);
    try testing.expectEqualStrings("/extra", c.entries[0].initrds[1]);
    try testing.expectEqualStrings("/boot/vmlinuz", c.entries[1].kernel);
    try testing.expectEqualStrings("root=UUID=1234 rw quiet", c.entries[1].cmdline);
    try testing.expectEqual(0, select(c, "Old").?);
    try testing.expectEqual(1, select(c, "").?);
    try testing.expectEqual(null, select(c, "7"));

    const m = try extlinux(arena, "label a\nkernel /a\nlabel b\nkernel /b\nmenu default\n", "/");
    try testing.expectEqual(1, m.default);
}

test bls {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]BlsFile{
        .{ .name = "abc-6.9.0.conf", .text = "title Fedora (6.9.0)\nversion 6.9.0\nlinux /vmlinuz-6.9.0\ninitrd /initramfs-6.9.0.img\noptions root=UUID=x ro\noptions rhgb\n" },
        .{ .name = "abc-6.10.2.conf", .text = "title Fedora (6.10.2)\nversion 6.10.2\nlinux /vmlinuz-6.10.2\ninitrd /a.img /b.img\noptions root=UUID=x ro\n" },
        .{ .name = "efi.conf", .text = "title Shell\nefi /shell.efi\n" },
        .{ .name = "notes.txt", .text = "linux /x" },
    };
    const c = try bls(arena, &files, "");
    try testing.expectEqual(2, c.entries.len);
    // 6.10.2 sorts before 6.9.0 (newest first).
    try testing.expectEqualStrings("abc-6.10.2", c.entries[0].id);
    try testing.expectEqual(2, c.entries[0].initrds.len);
    try testing.expectEqualStrings("root=UUID=x ro rhgb", c.entries[1].cmdline);
    try testing.expectEqual(0, c.default);
    const d = try bls(arena, &files, "timeout 3\ndefault abc-6.9*\n");
    try testing.expectEqual(1, d.default);
    try testing.expectEqual(.lt, versionOrder("6.9.0", "6.10.2"));
    try testing.expectEqual(.gt, versionOrder("a10", "a9"));
    try testing.expectEqual(.eq, versionOrder("x01", "x1"));
}

test "BLS: unified kernel images, boot counters, architectures" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]BlsFile{
        .{ .name = "arch-linux-lts.efi", .uki = .{ .path = "/EFI/Linux/arch-linux-lts.efi", .version = "6.6.1-lts" }, .device = .{ .partition = 1 } },
        .{ .name = "arch-linux-fallback.efi", .uki = .{ .path = "/EFI/Linux/arch-linux-fallback.efi", .version = "" } },
        .{ .name = "arch-linux.efi", .uki = .{ .path = "/EFI/Linux/arch-linux.efi", .version = "6.12.1" } },
        .{ .name = "os-6.14+0-3.efi", .uki = .{ .path = "/EFI/Linux/os-6.14+0-3.efi", .version = "6.14" } },
        .{ .name = "x.conf", .text = "title X\narchitecture x64\nlinux /x\n" },
        .{ .name = "abc+3.conf", .text = "title A\nsort-key a\narchitecture AA64\nuki /a.efi\n", .device = .{ .partition = 2 } },
    };
    const c = try bls(arena, &files, "");
    const want = [_]struct { []const u8, []const u8 }{ .{ "A", "abc" }, .{ "arch-linux (6.12.1)", "arch-linux.efi" }, .{ "arch-linux-lts (6.6.1-lts)", "arch-linux-lts.efi" }, .{ "arch-linux-fallback", "arch-linux-fallback.efi" }, .{ "os-6.14", "os-6.14.efi" } };
    try testing.expectEqual(want.len, c.entries.len);
    for (want, c.entries) |w, e| {
        try testing.expectEqualStrings(w[0], e.title);
        try testing.expectEqualStrings(w[1], e.id);
    }
    try testing.expectEqual(1, c.entries[2].device.?.partition);
    try testing.expectEqualStrings("/a.efi", c.entries[0].kernel);
    try testing.expectEqual(3, (try bls(arena, &files, "default arch-linux-f*\n")).default);
    try testing.expectEqual(4, (try bls(arena, &files, "default OS-*.efi\n")).default);
    try testing.expectEqual(0, (try bls(arena, &files, "default *.conf\n")).default);
    try testing.expectEqual(1, (try bls(arena, &files, "default *.efi\n")).default);
}

test "grub.cfg: random changes" {
    var prng: std.Random.DefaultPrng = .init(264);
    const r = prng.random();
    const heap = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(heap);
    const text = bootupd ++ "\nset default=\"1>0\"\nsubmenu s { menuentry 'b' --id x { search --label l --set=root ; linux ($root)/b $a \"${c}\" ; initrd /bi } }\n";
    const words = [_][]const u8{ "if ", "fi", "else ", "then ", "{", "}", ";", "\n", "'", "\"", "$", "${", "(", ")", "set ", "=", "search ", "configfile ", "source ", "menuentry ", "submenu ", "function f {", "\\\n", "--set " };
    for (0..5000) |_| {
        var fixed: std.heap.FixedBufferAllocator = .init(heap);
        var copy: std.ArrayList(u8) = .empty;
        try copy.appendSlice(fixed.allocator(), text);
        for (0..r.intRangeAtMost(usize, 1, 8)) |_| {
            const at = r.uintLessThan(usize, copy.items.len);
            if (r.boolean()) {
                try copy.insertSlice(fixed.allocator(), at, words[r.uintLessThan(usize, words.len)]);
            } else copy.replaceRangeAssumeCapacity(at, @min(r.uintLessThan(usize, 20), copy.items.len - at), "");
        }
        var files: TestFiles = .{ .files = &.{ .{ "label:boot/grub2/grub.cfg", copy.items }, .{ "/g/bootuuid.cfg", copy.items } } };
        const c = grub(fixed.allocator(), copy.items, "/g/grub.cfg", .{ .ctx = &files, .readFn = TestFiles.read }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expect(c.entries.len == 0 or c.default < c.entries.len);
        try testing.expect(files.reads < 200);
    }
}

test glob {
    for ([_]struct { []const u8, []const u8, bool }{ .{ "", "", true }, .{ "", "a", false }, .{ "*", "", true }, .{ "a*c", "abcbc", true }, .{ "a*b?", "aXbYbZ", true }, .{ "a*b", "abc", false }, .{ "a", "ab", false }, .{ "ab**", "ab", true } }) |c| {
        try testing.expectEqual(c[2], glob(c[0], c[1]));
    }
    // (Not in exponential time.)
    try testing.expect(!glob("a*" ** 1000 ++ "b", "a" ** 5000));
}

/// A grub.cfg alone.
fn grubText(gpa: std.mem.Allocator, text: []const u8) !Config {
    return grub(gpa, text, "/boot/grub/grub.cfg", null);
}

/// Files for the tests, as "<device>:<path>" (deviceName's names) and their text.
const TestFiles = struct {
    files: []const struct { []const u8, []const u8 },
    reads: u32 = 0,

    fn read(ctx: *anyopaque, device: ?Device, path: []const u8) FileError!?[]const u8 {
        const t: *TestFiles = @ptrCast(@alignCast(ctx));
        t.reads += 1;
        var buffer: [256]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const name = if (device) |d| try deviceName(fixed.allocator(), d) else "";
        for (t.files) |f| if (std.mem.startsWith(u8, f[0], name) and std.mem.eql(u8, f[0][name.len..], path)) return f[1];
        return null;
    }
};

test "grub.cfg on an EFI system partition" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const menu = "menuentry a { linux /vmlinuz ro ; initrd /initrd }\n";
    const Case = struct { stub: []const u8, at: []const u8, more: []const u8 = "x" };
    const cases = [_]Case{
        // Debian, Ubuntu
        .{ .stub = "search.fs_uuid 1234-ab root hd0,gpt1 \nset prefix=($root)'/boot/grub'\nconfigfile $prefix/grub.cfg\n", .at = "fs_uuid:1234-ab/boot/grub/grub.cfg" },
        // Fedora
        .{ .stub = "search --no-floppy --root-dev-only --fs-uuid --set=dev 1234-ab\nset prefix=($dev)/grub2\nexport $prefix\nconfigfile $prefix/grub.cfg\n", .at = "fs_uuid:1234-ab/grub2/grub.cfg" },
        // openSUSE
        .{ .stub = "set btrfs_relative_path=\"yes\"\nsearch --fs-uuid --set=root 1234-ab\nset prefix=(${root})/boot/grub2\nsource \"${prefix}/grub.cfg\"\n", .at = "fs_uuid:1234-ab/boot/grub2/grub.cfg" },
        // bootupd's, with /boot on its own partition, in the root filesystem, and with a UUID.
        .{ .stub = bootupd, .at = "label:boot/grub2/grub.cfg" },
        .{ .stub = bootupd, .at = "label:boot/boot/grub2/grub.cfg" },
        .{ .stub = bootupd, .at = "fs_uuid:1234-ab/grub2/grub.cfg", .more = "set BOOT_UUID=\"1234-ab\"\n" },
        // By the partition, a file on it; in the same filesystem.
        .{ .stub = "set root='hd0,gpt2'\nconfigfile /grub/grub.cfg\n", .at = "hd0,gpt2/grub/grub.cfg" },
        .{ .stub = "search --file --set /.disk-id\nconfigfile /grub/grub.cfg\n", .at = "file:/.disk-id/grub/grub.cfg" },
        .{ .stub = "configfile ${prefix}/x/grub.cfg\n", .at = "/EFI/debian/x/grub.cfg" },
        .{ .stub = "source $config_directory/custom.cfg", .at = "/EFI/debian/custom.cfg" },
    };
    for (cases) |c| {
        var files: TestFiles = .{ .files = &.{ .{ c.at, menu }, .{ "/EFI/debian/bootuuid.cfg", c.more } } };
        const config = try grub(arena, c.stub, "/EFI/debian/grub.cfg", .{ .ctx = &files, .readFn = TestFiles.read });
        try testing.expectEqual(1, config.entries.len);
        // The file's device: where it is, or GRUB's root if that was set.
        const slash = std.mem.indexOfScalar(u8, c.at, '/').?;
        const colon = std.mem.indexOfScalar(u8, c.at, ':');
        const path = c.at[if (colon != null and slash == colon.? + 1) std.mem.indexOfScalarPos(u8, c.at, slash + 1, '/').? else slash..];
        const name = c.at[0 .. c.at.len - path.len];
        try testing.expectEqualStrings(path, config.origin.?.path);
        if (config.entries[0].device) |d| try testing.expectEqualStrings(name, try deviceName(arena, d)) else try testing.expectEqualStrings("", name);
    }

    // The menu that `configfile` brings replaces what follows, `source` doesn't; a file that isn't
    // there changes nothing; no file runs twice, so none forever.
    var files: TestFiles = .{ .files = &.{ .{ "/a.cfg", menu }, .{ "/loop.cfg", "source /loop.cfg\nsource /loop2.cfg\nmenuentry l { linux /l }" }, .{ "/loop2.cfg", "configfile /loop.cfg\n" } } };
    const f: Files = .{ .ctx = &files, .readFn = TestFiles.read };
    const own = "\nmenuentry b { linux /b }";
    try testing.expectEqual(1, (try grub(arena, "configfile /a.cfg" ++ own, "/g.cfg", f)).entries.len);
    try testing.expectEqual(2, (try grub(arena, "source /a.cfg" ++ own, "/g.cfg", f)).entries.len);
    // One that an item of the menu opens isn't part of it.
    try testing.expectEqualStrings("b", (try grub(arena, "menuentry other { configfile /a.cfg }\nsubmenu s { configfile /a.cfg }" ++ own, "/g.cfg", f)).entries[0].title);
    try testing.expectEqualStrings("b", (try grub(arena, "configfile /none.cfg" ++ own, "/g.cfg", f)).entries[0].title);
    files.reads = 0;
    try testing.expectEqual(2, (try grub(arena, "source /loop.cfg\n" ** 100 ++ own, "/g.cfg", f)).entries.len);
    try testing.expectEqual(2, files.reads);
    // A chain without an end.
    const Endless = struct {
        n: u32 = 0,
        fn read(ctx: *anyopaque, _: ?Device, _: []const u8) FileError!?[]const u8 {
            const e: *@This() = @ptrCast(@alignCast(ctx));
            e.n += 1;
            return "source ${config_directory}/x/grub.cfg";
        }
    };
    var endless: Endless = .{};
    try testing.expectEqual(0, (try grub(arena, "source /x.cfg", "/g.cfg", .{ .ctx = &endless, .readFn = Endless.read })).entries.len);
    try testing.expectEqual(max_files - 1, endless.n);
}

/// What bootupd puts on the EFI system partition (Fedora's image-based systems).
const bootupd =
    \\if [ -e (md/md-boot) ]; then
    \\  set prefix=md/md-boot
    \\else
    \\  if [ -f ${config_directory}/bootuuid.cfg ]; then
    \\    source ${config_directory}/bootuuid.cfg
    \\  fi
    \\  if [ -n "${BOOT_UUID}" ]; then
    \\    search --fs-uuid "${BOOT_UUID}" --set prefix --no-floppy
    \\  else
    \\    search --label boot --set prefix --no-floppy
    \\  fi
    \\fi
    \\if [ -d ($prefix)/grub2 ]; then
    \\  set prefix=($prefix)/grub2
    \\  configfile $prefix/grub.cfg
    \\else
    \\  set prefix=($prefix)/boot/grub2
    \\  configfile $prefix/grub.cfg
    \\fi
    \\boot
;

test "grub.cfg: conditions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try grubText(arena,
        \\a=1
        \\if [ "$a" ]; then b=yes; if [ -n "" ]; then c=n; else c=m; fi; else b=no; if [ "$a" ]; then c=wrong; fi; fi
        \\if [ x$unknown = xy ]; then d=1; e="$a"; elif [ -z "$a" ]; then d="$d-2"; else d="$d-3"; fi
        \\fi
        \\else
        \\menuentry 'x' { linux /k $a $b $c $d $e }
    );
    try testing.expectEqualStrings("1 yes m -3 1", c.entries[0].cmdline);
}

test "grub.cfg: a regexp that can't match (Ubuntu's media), options before the title, empty variables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try grubText(arena,
        \\set cmdline=
        \\smbios --type 4 --get-string 5 --set proc_version
        \\regexp "Snapdragon.*" "$proc_version"
        \\if [ $? = 0 ]; then
        \\  if [ $lockdown != "y" ]; then
        \\    cutmem 0x8800000000 0x8fffffffff
        \\  fi
        \\  cmdline="clk_ignore_unused arm64.nopauth"
        \\else
        \\  other=yes
        \\fi
        \\menuentry "Try or Install Ubuntu Server" {
        \\    linux  /casper/vmlinuz $cmdline  ---  console=tty0 $other
        \\    initrd /casper/initrd
        \\}
        \\regexp "a*" "$proc_version"
        \\if [ $? = 0 ]; then known=no; fi
        \\menuentry --hotkey=g --class x 'Graphical' --id g { linux /k $known }
    );
    try testing.expectEqualStrings("--- console=tty0 yes", c.entries[0].cmdline);
    try testing.expectEqualStrings("Graphical", c.entries[1].title);
    try testing.expectEqualStrings("g", c.entries[1].id);
    try testing.expectEqualStrings("no", c.entries[1].cmdline);
}

test grub {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The shape Debian's grub-mkconfig writes.
    const c = try grubText(arena,
        \\if [ "${next_entry}" ] ; then
        \\   set default="${next_entry}"
        \\else
        \\   set default="0"
        \\fi
        \\function savedefault {
        \\  if [ -z "${boot_once}" ]; then
        \\    saved_entry="${chosen}"
        \\  fi
        \\}
        \\set linux_gfx_mode=
        \\export linux_gfx_mode
        \\menuentry 'Debian GNU/Linux' --class debian --class gnu-linux $menuentry_id_option 'gnulinux-simple-bba8' {
        \\    load_video
        \\    if [ x$grub_platform = xxen ]; then insmod xzio; insmod lzopio; fi
        \\    insmod part_gpt
        \\    set root='hd0,gpt1'
        \\    if [ x$feature_platform_search_hint = xy ]; then
        \\      search --no-floppy --fs-uuid --set=root --hint-bios=hd0,gpt1 --hint-efi=hd0,gpt1  bba8ec68-d9ff
        \\    else
        \\      search --no-floppy --fs-uuid --set=root bba8ec68-d9ff
        \\    fi
        \\    echo    'Loading Linux 6.12.118+deb13-cloud-arm64 ...'
        \\    linux    /boot/vmlinuz-6.12.118 root=PARTUUID=ab35 ro
        \\    echo    'Loading initial ramdisk ...'
        \\    initrd    /boot/initrd.img-6.12.118
        \\}
        \\submenu 'Advanced options for Debian GNU/Linux' $menuentry_id_option 'gnulinux-advanced-bba8' {
        \\    menuentry 'Debian GNU/Linux, with Linux 6.12.118' --class debian $menuentry_id_option 'gnulinux-6.12.118-advanced' {
        \\        set root='hd0,gpt1'
        \\        linux    /boot/vmlinuz-6.12.118 root=PARTUUID=ab35 ro
        \\        initrd    /boot/initrd.img-6.12.118
        \\    }
        \\    menuentry 'Debian GNU/Linux, with Linux 6.12.118 (recovery mode)' {
        \\        set gfxpayload="text"
        \\        linux    /boot/vmlinuz-6.12.118 root=PARTUUID=ab35 ro single $gfxpayload "a \"b\"" ${nope}x
        \\        initrd    /boot/initrd.img-6.12.118 (hd0,gpt2)/extra.img
        \\    }
        \\}
        \\if [ "$grub_platform" = "efi" ]; then
        \\  menuentry 'UEFI Firmware Settings' $menuentry_id_option 'uefi-firmware' {
        \\    fwsetup
        \\  }
        \\fi
    );
    try testing.expectEqual(3, c.entries.len);
    try testing.expectEqual(0, c.default);
    const e = c.entries[0];
    try testing.expectEqualStrings("Debian GNU/Linux", e.title);
    try testing.expectEqualStrings("gnulinux-simple-bba8", e.id);
    try testing.expectEqualStrings("/boot/vmlinuz-6.12.118", e.kernel);
    try testing.expectEqualStrings("root=PARTUUID=ab35 ro", e.cmdline);
    try testing.expectEqualStrings("/boot/initrd.img-6.12.118", e.initrds[0]);
    try testing.expectEqualStrings("bba8ec68-d9ff", e.device.?.fs_uuid);
    try testing.expectEqualStrings("0", e.path);
    try testing.expectEqualStrings("1>0", c.entries[1].path);
    try testing.expectEqual(1, c.entries[1].device.?.partition);
    const r = c.entries[2];
    try testing.expectEqualStrings("root=PARTUUID=ab35 ro single text a \"b\" x", r.cmdline);
    try testing.expectEqualStrings("1>1", r.path);
    const dev, const p = grubPath(r.initrds[1]);
    try testing.expectEqual(2, dev.?.partition);
    try testing.expectEqualStrings("/extra.img", p);

    // A default by title or path, and the search.fs_uuid form.
    const d = try grubText(arena,
        \\set default="1>0"
        \\search.fs_uuid 1234-ABCD root hd0,gpt15
        \\menuentry a { linux /a }
        \\submenu s { menuentry b { linux /b ; initrd /bi } }
    );
    try testing.expectEqual(2, d.entries.len);
    try testing.expectEqual(1, d.default);
    try testing.expectEqualStrings("/bi", d.entries[1].initrds[0]);
    try testing.expectEqualStrings("1234-ABCD", d.entries[0].device.?.fs_uuid);
}
