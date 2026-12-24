//! `--deny-local-nets`: the networks of the machine a server runs on, for the egress policy
//! (policy.zig) to deny besides the non-public ranges. On a LAN with IPv6 every device has a public
//! address, and a VPS's own services listen on one: guests could reach them from the inside, past
//! the router's or the provider's firewall.
//!
//! Denied are the machine's own addresses, the networks they are in, and the networks its routing
//! tables say are on one of its links (routes without a gateway). Not a default route, nor one that
//! stands for it (`tooWide`): on a point-to-point link or a VPN these have no gateway either, and
//! the internet is behind them. What `default_denied` covers anyway is left out.
//!
//! The kernel gives them (rtnetlink, which needs no privileges and works where /proc is restricted,
//! as by systemd's ProcSubset=pid). They change while the server runs (DHCP, a new IPv6 prefix from
//! the provider), so `watch` reads them again every `interval`.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const net = Io.net;
const policy = @import("policy.zig");
const Cidr = policy.Cidr;
const log = std.log.scoped(.local_nets);

/// How often `watch` reads them: a new network is reachable that long.
pub const interval: Io.Duration = .fromSeconds(10);

/// Always denied with them: Azure's host as its VMs see it (DHCP, DNS, the agent's API), on a
/// public address that isn't on the internet.
const azure_host: Cidr = .{ .family = .ip4, .bytes = .{ 168, 63, 129, 16 } ++ .{0} ** 12, .prefix = 32 };

pub const ReadError = error{ OutOfMemory, SystemResources, AccessDenied, Unsupported, Timeout, KeepsChanging, Malformed, Unexpected };

/// Appends the machine's networks, in any order and with repetitions.
pub const Read = fn (gpa: std.mem.Allocator, nets: *std.ArrayList(Cidr)) ReadError!void;

pub const LocalNets = struct {
    gpa: std.mem.Allocator,
    io: Io,
    read: *const Read,
    /// For `nets`: a policy checks addresses while `refresh` replaces them.
    mutex: Io.Mutex = .init,
    /// Sorted, none within another.
    nets: []const Cidr,

    /// Reads them once: without them the servers don't start.
    pub fn init(gpa: std.mem.Allocator, io: Io, read: *const Read) ReadError!LocalNets {
        return .{ .gpa = gpa, .io = io, .read = read, .nets = try readSorted(gpa, read) };
    }

    pub fn deinit(l: *LocalNets) void {
        l.gpa.free(l.nets);
    }

    /// Whether the address (`bytes`, 4 for IPv4, 16 for IPv6) is in one of them.
    pub fn contains(l: *LocalNets, family: net.IpAddress.Family, bytes: []const u8) bool {
        if (azure_host.contains(family, bytes)) return true;
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        for (l.nets) |cidr| if (cidr.contains(family, bytes)) return true;
        return false;
    }

    /// Reads them again; whether they changed. After an error the old ones stay.
    pub fn refresh(l: *LocalNets) ReadError!bool {
        const nets = try readSorted(l.gpa, l.read);
        // (Only this function writes `l.nets`.)
        const old = l.nets;
        if (nets.len == old.len) {
            for (nets, old) |a, b| {
                if (!std.meta.eql(a, b)) break;
            } else {
                l.gpa.free(nets);
                return false;
            }
        }
        l.mutex.lockUncancelable(l.io);
        l.nets = nets;
        l.mutex.unlock(l.io);
        l.gpa.free(old);
        return true;
    }

    /// Refreshes them until canceled.
    pub fn watch(l: *LocalNets) Io.Cancelable!void {
        return l.watchEvery(interval);
    }

    fn watchEvery(l: *LocalNets, duration: Io.Duration) Io.Cancelable!void {
        var failing = false;
        while (true) {
            try l.io.sleep(duration, .awake);
            if (l.refresh()) |changed| {
                if (failing) log.info("this machine's networks can be read again", .{});
                failing = false;
                if (changed) l.report();
            } else |err| {
                if (!failing) log.warn("reading this machine's networks: {t}; those read before stay denied", .{err});
                failing = true;
            }
        }
    }

    /// Logs what is denied. (On `watch`'s task, or before it runs.)
    pub fn report(l: *const LocalNets) void {
        if (l.nets.len == 0) return log.info("--deny-local-nets: this machine is only on private networks, which are denied anyway " ++
            "(in a container these are the container's: run it on the host's network, or name the host's with --deny)", .{});
        log.info("--deny-local-nets: denied, as networks of this machine: {f}", .{Listed{ .nets = l.nets }});
    }
};

const Listed = struct {
    nets: []const Cidr,

    const max = 32;

    pub fn format(l: Listed, w: *Io.Writer) Io.Writer.Error!void {
        for (l.nets[0..@min(max, l.nets.len)], 0..) |cidr, i| try w.print("{s}{f}", .{ if (i == 0) "" else ", ", cidr });
        if (l.nets.len > max) try w.print(" and {d} more", .{l.nets.len - max});
    }
};

fn readSorted(gpa: std.mem.Allocator, read: *const Read) ReadError![]const Cidr {
    var nets: std.ArrayList(Cidr) = .empty;
    defer nets.deinit(gpa);
    try read(gpa, &nets);
    std.mem.sort(Cidr, nets.items, {}, lessThan);
    // A network sorts right before those within it.
    var n: usize = 0;
    for (nets.items) |cidr| {
        if (n > 0 and within(cidr, nets.items[n - 1])) continue;
        nets.items[n] = cidr;
        n += 1;
    }
    return gpa.dupe(Cidr, nets.items[0..n]);
}

fn lessThan(_: void, a: Cidr, b: Cidr) bool {
    if (a.family != b.family) return a.family == .ip4;
    return switch (std.mem.order(u8, &a.bytes, &b.bytes)) {
        .lt => true,
        .gt => false,
        .eq => a.prefix < b.prefix,
    };
}

fn within(inner: Cidr, outer: Cidr) bool {
    return outer.prefix <= inner.prefix and outer.contains(inner.family, &inner.bytes);
}

/// Appends the network of `address` (as in a netlink message: 4 or 16 bytes), unless it is denied
/// anyway.
fn append(gpa: std.mem.Allocator, nets: *std.ArrayList(Cidr), family: net.IpAddress.Family, address: []const u8, prefix: u8) ReadError!void {
    const len: u8 = if (family == .ip4) 4 else 16;
    if (address.len != len or prefix > len * 8) return error.Malformed;
    var cidr: Cidr = .{ .family = family, .bytes = @splat(0), .prefix = prefix };
    @memcpy(cidr.bytes[0..len], address);
    // Without the bits after the prefix, so equal networks are equal.
    for (cidr.bytes[0..len], 0..) |*byte, i| {
        const bits = @min(8, prefix -| i * 8);
        byte.* &= @truncate(@as(u16, 0xff00) >> @intCast(bits));
    }
    for (policy.default_denied) |denied| if (within(cidr, denied)) return;
    try nets.append(gpa, cidr);
}

/// No network on a link is this large. A route that is stands for the default route: its halves
/// 0.0.0.0/1 and 128.0.0.0/1, or 2000::/3, as VPNs set them.
fn tooWide(family: net.IpAddress.Family, prefix: u8) bool {
    return prefix < @as(u8, if (family == .ip4) 8 else 12);
}

/// The networks the kernel knows: every interface's addresses, then every routing table's routes.
pub fn readKernel(gpa: std.mem.Allocator, nets: *std.ArrayList(Cidr)) ReadError!void {
    const buffer = try gpa.alloc(u8, 64 << 10);
    defer gpa.free(buffer);
    // The kernel says so if the tables changed while it listed them.
    for (0..10) |_| {
        nets.clearRetainingCapacity();
        if (try dump(gpa, nets, buffer, .RTM_GETADDR) and try dump(gpa, nets, buffer, .RTM_GETROUTE)) return;
    }
    return error.KeepsChanging;
}

fn check(rc: usize) ReadError!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .NOBUFS, .NOMEM, .MFILE, .NFILE => error.SystemResources,
        .PERM, .ACCES => error.AccessDenied,
        .AFNOSUPPORT, .PROTONOSUPPORT, .OPNOTSUPP, .INVAL, .NOSYS => error.Unsupported,
        .AGAIN => error.Timeout,
        else => error.Unexpected,
    };
}

/// Asks for all addresses or routes (IPv4 and IPv6) and appends the networks; false if they
/// changed meanwhile, so some may be missing.
fn dump(gpa: std.mem.Allocator, nets: *std.ArrayList(Cidr), buffer: []u8, what: linux.NetlinkMessageType) ReadError!bool {
    const fd: linux.fd_t = @intCast(try check(linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, linux.NETLINK.ROUTE)));
    defer _ = linux.close(fd);
    // It answers at once; this is only so nothing can hang.
    const limit: linux.timeval = .{ .sec = 5, .usec = 0 };
    _ = try check(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&limit), @sizeOf(linux.timeval)));
    // (The largest of the headers the two take, `rtmsg`; all zero is every family.)
    const Request = extern struct { header: linux.nlmsghdr, body: [12]u8 };
    const request: Request = .{
        .header = .{ .len = @sizeOf(Request), .type = what, .flags = linux.NLM_F_REQUEST | linux.NLM_F_DUMP, .seq = 1, .pid = 0 },
        .body = @splat(0),
    };
    const kernel: linux.sockaddr.nl = .{ .pid = 0, .groups = 0 };
    _ = try check(linux.sendto(fd, std.mem.asBytes(&request), @sizeOf(Request), 0, @ptrCast(&kernel), @sizeOf(linux.sockaddr.nl)));
    var consistent = true;
    while (true) {
        // With MSG_TRUNC it returns the whole length, also of what didn't fit.
        const rc = linux.recvfrom(fd, buffer.ptr, buffer.len, linux.MSG.TRUNC, null, null);
        if (linux.errno(rc) == .INTR) continue;
        const n = try check(rc);
        if (n > buffer.len) return error.Malformed;
        switch (try parse(gpa, nets, buffer[0..n])) {
            .more => {},
            .changed => consistent = false,
            .done => return consistent,
            .done_changed => return false,
        }
    }
}

const Parsed = enum { more, changed, done, done_changed };

/// Appends the networks of the messages in `data`, one read from a netlink socket.
fn parse(gpa: std.mem.Allocator, nets: *std.ArrayList(Cidr), data: []const u8) ReadError!Parsed {
    var changed = false;
    var rest = data;
    while (rest.len > 0) {
        if (rest.len < @sizeOf(linux.nlmsghdr)) return error.Malformed;
        const header = std.mem.bytesToValue(linux.nlmsghdr, rest[0..@sizeOf(linux.nlmsghdr)]);
        if (header.len < @sizeOf(linux.nlmsghdr) or header.len > rest.len) return error.Malformed;
        const body = rest[@sizeOf(linux.nlmsghdr)..header.len];
        if (header.flags & linux.NLM_F_DUMP_INTR != 0) changed = true;
        switch (header.type) {
            .DONE, .ERROR => |t| {
                // An errno, negative; 0 (or nothing, at the end) if all went well.
                const code: i32 = if (body.len >= 4) @bitCast(body[0..4].*) else 0;
                if (code < 0) _ = try check(@bitCast(@as(isize, code)));
                if (t == .ERROR) return error.Malformed;
                return if (changed) .done_changed else .done;
            },
            .OVERRUN => return error.SystemResources,
            .RTM_NEWADDR => try parseAddress(gpa, nets, body),
            .RTM_NEWROUTE => try parseRoute(gpa, nets, body),
            else => {},
        }
        rest = rest[@min(rest.len, std.mem.alignForward(usize, header.len, 4))..];
    }
    return if (changed) .changed else .more;
}

fn familyOf(value: u8) ?net.IpAddress.Family {
    return switch (value) {
        linux.AF.INET => .ip4,
        linux.AF.INET6 => .ip6,
        // MPLS and the multicast routing tables answer too.
        else => null,
    };
}

/// The attributes after a message's own header.
const Attributes = struct {
    rest: []const u8,

    fn next(a: *Attributes) ReadError!?struct { u16, []const u8 } {
        if (a.rest.len == 0) return null;
        if (a.rest.len < 4) return error.Malformed;
        const len = std.mem.bytesToValue(u16, a.rest[0..2]);
        // (The upper two bits are flags.)
        const kind = std.mem.bytesToValue(u16, a.rest[2..4]) & 0x3fff;
        if (len < 4 or len > a.rest.len) return error.Malformed;
        const value = a.rest[4..len];
        a.rest = a.rest[@min(a.rest.len, std.mem.alignForward(usize, len, 4))..];
        return .{ kind, value };
    }
};

/// `struct ifaddrmsg` (linux/if_addr.h) and attributes: an address of an interface.
fn parseAddress(gpa: std.mem.Allocator, nets: *std.ArrayList(Cidr), body: []const u8) ReadError!void {
    if (body.len < 8) return error.Malformed;
    const family = familyOf(body[0]) orelse return;
    const prefix = body[1];
    var attributes: Attributes = .{ .rest = body[8..] };
    while (try attributes.next()) |attribute| {
        const kind, const value = attribute;
        const full: u8 = if (family == .ip4) 32 else 128;
        switch (kind) {
            // The machine's own, which on a point-to-point link isn't IFA_ADDRESS.
            @intFromEnum(linux.IFA.LOCAL) => try append(gpa, nets, family, value, full),
            // The prefix is this one's: the peer's on a point-to-point link, else its own.
            @intFromEnum(linux.IFA.ADDRESS) => try append(gpa, nets, family, value, if (tooWide(family, prefix)) full else prefix),
            else => {},
        }
    }
}

/// `struct rtmsg` (linux/rtnetlink.h) and attributes: a route of any table.
fn parseRoute(gpa: std.mem.Allocator, nets: *std.ArrayList(Cidr), body: []const u8) ReadError!void {
    if (body.len < 12) return error.Malformed;
    const family = familyOf(body[0]) orelse return;
    const prefix = body[1];
    if (tooWide(family, prefix)) return;
    // RTN_UNICAST, _LOCAL, _BROADCAST and _ANYCAST; the others lead nowhere (unreachable...).
    // RTN_LOCAL may be a whole network the machine answers for.
    if (body[7] < 1 or body[7] > 4) return;
    // RTM_F_CLONED: what the kernel remembers of one destination, not a route.
    if (std.mem.bytesToValue(u32, body[8..12]) & 0x200 != 0) return;
    var destination: ?[]const u8 = null;
    var gateway = false;
    var attributes: Attributes = .{ .rest = body[12..] };
    while (try attributes.next()) |attribute| {
        const kind, const value = attribute;
        switch (kind) {
            rta_dst => destination = value,
            rta_gateway, rta_via => gateway = true,
            rta_multipath => gateway = try allHaveGateways(value),
            else => {},
        }
    }
    if (gateway) return;
    try append(gpa, nets, family, destination orelse return error.Malformed, prefix);
}

const rta_dst = 1;
const rta_gateway = 5;
const rta_multipath = 9;
/// A gateway of the other family.
const rta_via = 18;

/// Whether each of a multipath route's hops (`struct rtnexthop` and attributes) has a gateway.
fn allHaveGateways(hops: []const u8) ReadError!bool {
    var rest = hops;
    while (rest.len > 0) {
        if (rest.len < 8) return error.Malformed;
        const len = std.mem.bytesToValue(u16, rest[0..2]);
        if (len < 8 or len > rest.len) return error.Malformed;
        var gateway = false;
        var attributes: Attributes = .{ .rest = rest[8..len] };
        while (try attributes.next()) |attribute| if (attribute[0] == rta_gateway or attribute[0] == rta_via) {
            gateway = true;
        };
        if (!gateway) return false;
        rest = rest[@min(rest.len, std.mem.alignForward(usize, len, 4))..];
    }
    return true;
}

const testing = std.testing;

/// Netlink messages as the kernel writes them, for the tests.
const Fixture = struct {
    bytes: std.ArrayList(u8) = .empty,

    const Attribute = struct { u16, []const u8 };

    fn deinit(f: *Fixture) void {
        f.bytes.deinit(testing.allocator);
    }

    fn message(f: *Fixture, kind: linux.NetlinkMessageType, flags: u16, body: []const u8, attributes: []const Attribute) !void {
        const start = f.bytes.items.len;
        const header: linux.nlmsghdr = .{ .len = 0, .type = kind, .flags = flags | linux.NLM_F_MULTI, .seq = 1, .pid = 7 };
        try f.bytes.appendSlice(testing.allocator, std.mem.asBytes(&header));
        try f.bytes.appendSlice(testing.allocator, body);
        for (attributes) |a| try f.attribute(a);
        const len: u32 = @intCast(f.bytes.items.len - start);
        @memcpy(f.bytes.items[start..][0..4], std.mem.asBytes(&len));
    }

    fn attribute(f: *Fixture, a: Attribute) !void {
        const len: u16 = @intCast(4 + a[1].len);
        try f.bytes.appendSlice(testing.allocator, std.mem.asBytes(&len));
        try f.bytes.appendSlice(testing.allocator, std.mem.asBytes(&a[0]));
        try f.bytes.appendSlice(testing.allocator, a[1]);
        try f.bytes.appendNTimes(testing.allocator, 0, std.mem.alignForward(usize, len, 4) - len);
    }

    fn address(f: *Fixture, comptime text: []const u8, comptime peer: ?[]const u8) !void {
        const own = comptime Cidr.parse(text) catch unreachable;
        const other = comptime Cidr.parse(peer orelse text) catch unreachable;
        const len = if (own.family == .ip4) 4 else 16;
        const local: Attribute = .{ 2, own.bytes[0..len] };
        const body = [8]u8{ familyByte(own.family), other.prefix, 0x80, 0, 2, 0, 0, 0 };
        // (Without a peer IPv6 addresses have no IFA_LOCAL.)
        const attributes = [_]Attribute{ .{ 3, "eth0\x00" }, .{ 1, other.bytes[0..len] }, local };
        try f.message(.RTM_NEWADDR, 0, &body, if (own.family == .ip6 and peer == null) attributes[0..2] else &attributes);
    }

    const Route = struct { type: u8 = 1, flags: u32 = 0, gateway: ?[]const u8 = null, via: ?[]const u8 = null, hops: ?[]const u8 = null };

    fn route(f: *Fixture, comptime text: []const u8, r: Route) !void {
        const to = comptime Cidr.parse(text) catch unreachable;
        const len = if (to.family == .ip4) 4 else 16;
        var body: [12]u8 = .{ familyByte(to.family), to.prefix, 0, 0, 254, 2, 0, r.type } ++ .{0} ** 4;
        body[8..12].* = @bitCast(r.flags);
        var attributes: [6]Attribute = undefined;
        var n: usize = 0;
        for ([_]struct { u16, ?[]const u8 }{
            // RTA_TABLE; a default route has no RTA_DST.
            .{ 15, "\xfe\x00\x00\x00" },
            .{ rta_dst, if (to.prefix == 0) null else to.bytes[0..len] },
            .{ rta_gateway, r.gateway },
            .{ rta_via, r.via },
            .{ rta_multipath, r.hops },
            .{ 4, "\x02\x00\x00\x00" },
        }) |a| if (a[1]) |value| {
            attributes[n] = .{ a[0], value };
            n += 1;
        };
        try f.message(.RTM_NEWROUTE, 0, &body, attributes[0..n]);
    }

    fn familyByte(family: net.IpAddress.Family) u8 {
        return if (family == .ip4) linux.AF.INET else linux.AF.INET6;
    }

    /// What `readSorted` makes of the messages is `expected`, as `Listed` writes it.
    fn expect(f: *const Fixture, expected: []const u8) !void {
        const One = struct {
            var data: []const u8 = undefined;
            fn read(gpa: std.mem.Allocator, nets: *std.ArrayList(Cidr)) ReadError!void {
                if (try parse(gpa, nets, data) != .more) return error.Unexpected;
            }
        };
        One.data = f.bytes.items;
        const nets = try readSorted(testing.allocator, One.read);
        defer testing.allocator.free(nets);
        var buffer: [2048]u8 = undefined;
        try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "{f}", .{Listed{ .nets = nets }}));
    }
};

test "addresses: the network of each, a lone /32 and /128, both ends of a point-to-point link" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.address("127.0.0.1/8", null);
    try f.address("::1/128", null);
    try f.address("192.168.1.7/24", null);
    try f.address("fe80::1234/64", null);
    try f.expect("");

    // A LAN with IPv6: the address SLAAC made, and a temporary one.
    try f.address("2a02:8071:1:2:aaaa::5/64", null);
    try f.address("2a02:8071:1:2:bbbb::6/64", null);
    // A VPS: one with a neighbourhood, one address of its own.
    try f.address("5.6.7.200/22", null);
    try f.address("9.9.9.9/32", null);
    try f.address("2a01:4f8::1/128", null);
    // PPP: the peer is on another network, and an address whose prefix is a mistake.
    try f.address("11.0.0.1/32", "12.0.0.1/32");
    try f.address("2a01:1::1/128", "2a01:1::2/128");
    try f.address("13.0.0.1/0", null);
    try f.expect("5.6.4.0/22, 9.9.9.9/32, 11.0.0.1/32, 12.0.0.1/32, 13.0.0.1/32, " ++
        "2a01:1::1/128, 2a01:1::2/128, 2a01:4f8::1/128, 2a02:8071:1:2::/64");
}

test "routes: those on a link, not the default one or its stand-ins, nor those through a gateway" {
    var f: Fixture = .{};
    defer f.deinit();
    const router6 = "\xfe\x80" ++ "\x00" ** 13 ++ "\x01";
    try f.route("0.0.0.0/0", .{ .gateway = "\xc0\xa8\x01\x01" });
    try f.route("::/0", .{ .gateway = router6 });
    // Without a gateway: a point-to-point link or a VPN, with all of the internet behind it.
    try f.route("0.0.0.0/0", .{});
    try f.route("::/0", .{});
    try f.route("0.0.0.0/1", .{});
    try f.route("128.0.0.0/1", .{});
    try f.route("2000::/3", .{});
    // Private ones are denied anyway.
    try f.route("192.168.1.0/24", .{});
    try f.route("fe80::/64", .{});
    try f.route("ff00::/8", .{ .type = 5 });
    // Through a gateway, of the other family too, or all of several.
    try f.route("20.0.0.0/16", .{ .gateway = "\xc0\xa8\x01\x01" });
    try f.route("20.1.0.0/16", .{ .via = "\x0a\x00" ++ router6 });
    try f.route("2a00:1::/48", .{ .gateway = router6 });
    const hop = "\x10\x00\x00\x00\x02\x00\x00\x00" ++ "\x08\x00\x05\x00\xc0\xa8\x01\x01";
    try f.route("20.2.0.0/16", .{ .hops = hop ++ hop });
    // Nowhere, and what the kernel remembers of a destination.
    try f.route("20.3.0.0/16", .{ .type = 7 });
    try f.route("20.4.0.0/16", .{ .type = 6 });
    try f.route("2a00:2::5/128", .{ .flags = 0x200 });
    try f.expect("");

    try f.route("5.6.7.0/24", .{});
    try f.route("5.6.7.255/32", .{ .type = 3 });
    try f.route("2a02:8071:1:2::/64", .{});
    try f.route("2a02:8071:1:2::/128", .{ .type = 4 });
    // A network the machine answers for itself (`ip route add local`).
    try f.route("2a01:4f8:1::/48", .{ .type = 2 });
    // One of the ways there is the link itself.
    try f.route("21.0.0.0/16", .{ .hops = hop ++ "\x08\x00\x00\x00\x02\x00\x00\x00" });
    try f.expect("5.6.7.0/24, 21.0.0.0/16, 2a01:4f8:1::/48, 2a02:8071:1:2::/64");
}

test "messages: the end, an error, a change meanwhile, other families, and none that is cut off" {
    const gpa = testing.allocator;
    var nets: std.ArrayList(Cidr) = .empty;
    defer nets.deinit(gpa);
    var f: Fixture = .{};
    defer f.deinit();
    // Multicast routing (RTNL_FAMILY_IPMR) and links.
    try f.message(.RTM_NEWROUTE, 0, &(.{ 128, 32 } ++ .{0} ** 10), &.{});
    try f.message(.RTM_NEWLINK, 0, &@as([16]u8, @splat(0)), &.{});
    try f.address("5.6.7.8/24", null);
    try testing.expectEqual(.more, try parse(gpa, &nets, f.bytes.items));
    try testing.expectEqual(2, nets.items.len);
    // Cut anywhere it is refused, or read up to a message's end.
    for (0..f.bytes.items.len) |len| {
        const cut = try gpa.dupe(u8, f.bytes.items[0..len]);
        defer gpa.free(cut);
        nets.clearRetainingCapacity();
        const result = parse(gpa, &nets, cut) catch |err| {
            try testing.expectEqual(error.Malformed, err);
            continue;
        };
        try testing.expect(result == .more and nets.items.len == 0);
    }
    try f.message(.DONE, 0, "\x00\x00\x00\x00", &.{});
    try testing.expectEqual(.done, try parse(gpa, &nets, f.bytes.items));
    f.bytes.clearRetainingCapacity();
    try f.address("5.6.7.8/24", null);
    std.mem.bytesAsValue(linux.nlmsghdr, f.bytes.items[0..16]).flags |= linux.NLM_F_DUMP_INTR;
    try testing.expectEqual(.changed, try parse(gpa, &nets, f.bytes.items));
    try f.message(.DONE, 0, "\x00\x00\x00\x00", &.{});
    try testing.expectEqual(.done_changed, try parse(gpa, &nets, f.bytes.items));
    f.bytes.clearRetainingCapacity();
    try f.message(.ERROR, 0, std.mem.asBytes(&@as(i32, -@as(i32, @intFromEnum(linux.E.OPNOTSUPP)))), &.{});
    try testing.expectError(error.Unsupported, parse(gpa, &nets, f.bytes.items));
}

test "this machine's: the kernel answers" {
    var nets: std.ArrayList(Cidr) = .empty;
    defer nets.deinit(testing.allocator);
    // (What it has can't be known here, and private networks are left out.)
    try readKernel(testing.allocator, &nets);
}

/// A machine whose networks a test sets.
pub const Fake = struct {
    pub var nets: []const []const u8 = &.{};
    pub var failure: ?ReadError = null;
    pub var reads: std.atomic.Value(u32) = .init(0);

    pub fn read(gpa: std.mem.Allocator, out: *std.ArrayList(Cidr)) ReadError!void {
        defer _ = reads.fetchAdd(1, .release);
        if (failure) |err| return err;
        for (nets) |text| {
            const cidr = Cidr.parse(text) catch unreachable;
            try append(gpa, out, cidr.family, cidr.bytes[0..if (cidr.family == .ip4) 4 else 16], cidr.prefix);
        }
    }
};

test "refresh: a new prefix replaces the old one, an error keeps it, and none at the start is an error" {
    const io = testing.io;
    Fake.failure = error.Timeout;
    try testing.expectError(error.Timeout, LocalNets.init(testing.allocator, io, Fake.read));
    Fake.failure = null;
    Fake.nets = &.{ "5.6.7.8/32", "2a02:1:2:3::5/64", "2a02:1:2:3::/128", "10.0.0.0/8" };
    var local: LocalNets = try .init(testing.allocator, io, Fake.read);
    defer local.deinit();
    try testing.expectEqual(2, local.nets.len);
    const old = (try Cidr.parse("2a02:1:2:3:ffff::1")).bytes;
    const new = (try Cidr.parse("2a02:1:2:4:ffff::1")).bytes;
    try testing.expect(local.contains(.ip6, &old) and !local.contains(.ip6, &new));
    try testing.expect(local.contains(.ip4, &.{ 5, 6, 7, 8 }) and !local.contains(.ip4, &.{ 5, 6, 7, 9 }));
    try testing.expect(local.contains(.ip4, &.{ 168, 63, 129, 16 }));
    try testing.expect(!try local.refresh());
    Fake.failure = error.SystemResources;
    try testing.expectError(error.SystemResources, local.refresh());
    try testing.expect(local.contains(.ip6, &old));
    Fake.failure = null;

    // While it runs.
    Fake.nets = &.{"2a02:1:2:4::5/64"};
    var watching = try io.concurrent(LocalNets.watchEvery, .{ &local, Io.Duration.fromMilliseconds(1) });
    defer watching.cancel(io) catch {};
    const reads = Fake.reads.load(.acquire);
    while (Fake.reads.load(.acquire) < reads + 2) try io.sleep(.fromMilliseconds(1), .awake);
    try testing.expect(!local.contains(.ip6, &old) and local.contains(.ip6, &new));
    try testing.expect(!local.contains(.ip4, &.{ 5, 6, 7, 8 }));
}
