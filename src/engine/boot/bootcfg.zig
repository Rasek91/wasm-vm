//! The boot configurations the direct loader understands, parsed into the same entries: a
//! title, a kernel, initrds and a command line.
//!
//! - extlinux.conf (syslinux, U-Boot's distro boot): LABEL, MENU LABEL, KERNEL/LINUX, INITRD
//!   (comma-separated), APPEND (its initrd= too), DEFAULT and MENU DEFAULT. Relative paths are
//!   relative to the file's directory.
//! - Boot Loader Specification entries (`/loader/entries/*.conf`): title, version, linux,
//!   initrd, options, sort-key; sorted the way systemd-boot does, with loader.conf's default.
//! - grub.cfg, as grub-mkconfig writes it (Debian, Ubuntu): menuentry and submenu, linux and
//!   initrd (and their 16/efi forms), `set root=`, search (--fs-uuid, --label, --file and the
//!   search.* forms) and `set default=`. Variables set with `set` are expanded; conditionals
//!   aren't evaluated (both branches run, in order), functions are skipped. Not a GRUB shell.

const std = @import("std");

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
    /// grub: its place in the menu ("0", "1>2").
    path: []const u8 = "",
};

pub const Config = struct {
    entries: []Entry,
    default: usize = 0,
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

pub const BlsFile = struct { name: []const u8, text: []const u8 };

/// Parses BLS entry files (their names without the directory) and loader.conf (empty if none).
pub fn bls(gpa: std.mem.Allocator, files: []const BlsFile, loader_conf: []const u8) !Config {
    const Parsed = struct { entry: Entry, version: []const u8, sort_key: []const u8, machine_id: []const u8 };
    var parsed: std.ArrayList(Parsed) = .empty;
    for (files) |f| {
        if (!std.mem.endsWith(u8, f.name, ".conf")) continue;
        const id = f.name[0 .. f.name.len - ".conf".len];
        var p: Parsed = .{ .entry = .{ .title = id, .id = id }, .version = "", .sort_key = "", .machine_id = "" };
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
            } else if (std.mem.eql(u8, key, "linux")) {
                p.entry.kernel = value;
            } else if (std.mem.eql(u8, key, "initrd")) {
                var words = std.mem.tokenizeAny(u8, value, " \t");
                while (words.next()) |w| try initrds.append(gpa, w);
            } else if (std.mem.eql(u8, key, "options")) {
                if (options.items.len > 0) try options.append(gpa, ' ');
                try options.appendSlice(gpa, value);
            }
        }
        if (p.entry.kernel.len == 0) continue; // an EFI program, or broken
        p.entry.initrds = initrds.items;
        p.entry.cmdline = options.items;
        try parsed.append(gpa, p);
    }
    // systemd-boot's order: entries with a sort-key first, by it, then machine-id, then version
    // (newest first); the others by their id, newest version first.
    std.mem.sort(Parsed, parsed.items, {}, struct {
        fn lt(_: void, a: Parsed, b: Parsed) bool {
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
        for (entries, 0..) |e, i| if (glob(want, e.id)) {
            config.default = i;
            break;
        };
    }
    return config;
}

/// `*` and `?` globbing (loader.conf's default).
fn glob(pattern: []const u8, name: []const u8) bool {
    if (pattern.len == 0) return name.len == 0;
    if (pattern[0] == '*') {
        var i: usize = 0;
        while (i <= name.len) : (i += 1) if (glob(pattern[1..], name[i..])) return true;
        return false;
    }
    if (name.len == 0) return false;
    if (pattern[0] != '?' and pattern[0] != name[0]) return false;
    return glob(pattern[1..], name[1..]);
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

const Grub = struct {
    gpa: std.mem.Allocator,
    vars: std.StringHashMapUnmanaged([]const u8) = .empty,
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

    fn command(g: *Grub, args: []const []const u8) !void {
        if (args.len == 0) return;
        const cmd = args[0];
        const eql = std.mem.eql;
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
            const title = if (args.len > 1 and !eql(u8, args[1], "{")) args[1] else "";
            const level = g.counts.items.len - 1;
            const index = g.counts.items[level];
            g.counts.items[level] += 1;
            var path: std.ArrayList(u8) = .empty;
            for (g.menu.items) |m| try path.print(g.gpa, "{d}>", .{m});
            try path.print(g.gpa, "{d}", .{index});
            // The id: after --id, else the last argument that isn't an option's value.
            var id: []const u8 = "";
            var k: usize = 2;
            while (k < args.len and !eql(u8, args[k], "{")) : (k += 1) {
                const a = args[k];
                if (eql(u8, a, "--id")) {
                    if (k + 1 < args.len) id = args[k + 1];
                    k += 1;
                } else if (eql(u8, a, "--class") or eql(u8, a, "--users") or eql(u8, a, "--hotkey")) {
                    k += 1;
                } else if (!std.mem.startsWith(u8, a, "--") and id.len == 0) {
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
                e.* = .{ .title = title, .id = id, .path = path.items, .device = g.global_device };
                g.current = e;
            }
        } else if (opens) {
            try g.blocks.append(g.gpa, .other);
        } else if (eql(u8, cmd, "set") and args.len > 1) {
            const eq = std.mem.indexOfScalar(u8, args[1], '=') orelse return;
            const name = args[1][0..eq];
            const value = args[1][eq + 1 ..];
            try g.vars.put(g.gpa, name, value);
            if (eql(u8, name, "root")) try g.setRoot(value);
            if (eql(u8, name, "default") and g.current == null and value.len > 0) g.default = value;
        } else if (eql(u8, cmd, "search") or std.mem.startsWith(u8, cmd, "search.")) {
            try g.search(args);
        } else if (g.current) |e| {
            if (eql(u8, cmd, "linux") or eql(u8, cmd, "linux16") or eql(u8, cmd, "linuxefi")) {
                if (args.len < 2) return;
                e.kernel = args[1];
                e.cmdline = try std.mem.join(g.gpa, " ", args[2..]);
                e.device = g.entry_device orelse g.global_device;
            } else if (eql(u8, cmd, "initrd") or eql(u8, cmd, "initrd16") or eql(u8, cmd, "initrdefi")) {
                e.initrds = try g.gpa.dupe([]const u8, args[1..]);
            }
        }
    }

    fn setDevice(g: *Grub, d: ?Device) void {
        if (g.current != null) g.entry_device = d else g.global_device = d;
    }

    /// `set root=hd0,gpt1` (or msdos1, or (hd0,1)).
    fn setRoot(g: *Grub, value: []const u8) !void {
        g.setDevice(partitionOf(value));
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
            } else if ((eql(u8, a, "--set") or eql(u8, a, "-s")) and k + 1 < args.len) {
                k += 1;
                variable = args[k];
            } else if (std.mem.startsWith(u8, a, "-")) {
                continue; // --no-floppy, --hint...
            } else {
                try positional.append(g.gpa, a);
            }
        }
        if (positional.items.len == 0) return;
        value = positional.items[0];
        // search.fs_uuid <uuid> [variable]
        if (std.mem.startsWith(u8, args[0], "search.") and positional.items.len > 1) variable = positional.items[1];
        if (!eql(u8, variable, "root")) return;
        g.setDevice(switch (kind) {
            .fs_uuid => .{ .fs_uuid = value.? },
            .label => .{ .label = value.? },
            .file => .{ .file = value.? },
        });
    }
};

/// The partition number in a GRUB device name: `hd0,gpt1`, `(hd0,msdos2)`, `hd0,1`.
fn partitionOf(name: []const u8) ?Device {
    const s = std.mem.trim(u8, name, "()");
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
    return .{ partitionOf(path[0 .. close + 1]), path[close + 1 ..] };
}

/// Parses a grub.cfg.
pub fn grub(gpa: std.mem.Allocator, text: []const u8) !Config {
    var g: Grub = .{ .gpa = gpa };
    try g.counts.append(gpa, 0);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var pending: std.ArrayList(u8) = .empty;
    while (lines.next()) |raw| {
        // A backslash at the end joins the next line.
        if (std.mem.endsWith(u8, std.mem.trimEnd(u8, raw, "\r"), "\\")) {
            const l = std.mem.trimEnd(u8, raw, "\r");
            try pending.appendSlice(gpa, l[0 .. l.len - 1]);
            continue;
        }
        try pending.appendSlice(gpa, raw);
        const line = try pending.toOwnedSlice(gpa);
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
    var entries: std.ArrayList(Entry) = .empty;
    for (g.entries.items) |e| if (e.kernel.len > 0) try entries.append(gpa, e);
    var config: Config = .{ .entries = entries.items };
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

test grub {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The shape Debian's grub-mkconfig writes.
    const c = try grub(arena,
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
    const d = try grub(arena,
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
