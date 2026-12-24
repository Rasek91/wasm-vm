//! The egress policy of `wasm-vm wisp`: which destinations a client may open streams to.
//! Without it the server would be an open proxy into the network it runs in (cloud metadata
//! endpoints, the host's loopback services, the private network).
//!
//! By default everything public is allowed, and these are denied:
//! - non-public IPv4 and IPv6 ranges (`default_denied`): private, loopback, link-local, CGNAT,
//!   multicast, unspecified, documentation, benchmarking, reserved, ULA, NAT64-local, 6to4 and
//!   Teredo tunnels;
//! - port 25 (SMTP, to keep the server from becoming a spam relay);
//! - with `--deny-local-nets`, the networks the server's machine is on, whatever their addresses
//!   (localnets.zig).
//! IPv4-mapped (`::ffff:a.b.c.d`) and NAT64 (`64:ff9b::a.b.c.d`) IPv6 addresses are judged as the
//! IPv4 address they embed.
//!
//! Rules (`--allow` / `--deny`) are CIDRs or IP addresses, hostnames (`example.com` exactly,
//! `*.example.com` for its subdomains) and ports (`port:25`, `port:6660-6669`). Precedence:
//! 1. a matching deny rule always blocks;
//! 2. a matching allow CIDR or port rule lifts the default denials for that address or port;
//! 3. the defaults above.
//! With `allow_only`, a destination must also match the allow rules, each kind on its own:
//! - with allow CIDRs or hostnames (or no allow rules at all), its address must match an allow
//!   CIDR, or the name the client asked for an allow host rule;
//! - with allow ports, its port must be one of them.
//! So `port:` rules alone restrict the ports and leave the addresses to the defaults
//! (`--allow port:443 --allow-only`: any public address, port 443 only), and both kinds together
//! restrict both. An allowed hostname doesn't lift the default address denials: what it resolves
//! to is checked like any address, so a name pointed at a private address (DNS rebinding) stays
//! blocked. Nor does an allowed port lift them.
//!
//! The server resolves hostnames itself, checks every resolved address and connects only to
//! checked addresses.

const std = @import("std");
const IpAddress = std.Io.net.IpAddress;
const LocalNets = @import("localnets.zig").LocalNets;

/// An address prefix. IPv4 prefixes keep the address in the first 4 bytes.
pub const Cidr = struct {
    family: IpAddress.Family,
    bytes: [16]u8,
    prefix: u8,

    pub fn parse(text: []const u8) error{InvalidRule}!Cidr {
        const slash = std.mem.findScalar(u8, text, '/');
        const addr_text = text[0 .. slash orelse text.len];
        const addr = IpAddress.parse(addr_text, 0) catch return error.InvalidRule;
        const max: u8 = switch (addr) {
            .ip4 => 32,
            .ip6 => 128,
        };
        const prefix = if (slash) |i| std.fmt.parseInt(u8, text[i + 1 ..], 10) catch return error.InvalidRule else max;
        if (prefix > max) return error.InvalidRule;
        var cidr: Cidr = .{ .family = addr, .bytes = @splat(0), .prefix = prefix };
        switch (addr) {
            .ip4 => |a| cidr.bytes[0..4].* = a.bytes,
            .ip6 => |a| cidr.bytes = a.bytes,
        }
        return cidr;
    }

    fn lit(comptime text: []const u8) Cidr {
        comptime {
            @setEvalBranchQuota(10_000);
            return parse(text) catch unreachable;
        }
    }

    /// Whether `bytes` (4 for IPv4, 16 for IPv6) of `family` lies in the prefix.
    pub fn contains(c: Cidr, family: IpAddress.Family, bytes: []const u8) bool {
        if (family != c.family) return false;
        const full = c.prefix / 8;
        if (!std.mem.eql(u8, c.bytes[0..full], bytes[0..full])) return false;
        const rest = c.prefix % 8;
        if (rest == 0) return true;
        const mask = @as(u8, 0xff) << @intCast(8 - rest);
        return (c.bytes[full] ^ bytes[full]) & mask == 0;
    }

    pub fn format(c: Cidr, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (c.family) {
            .ip4 => try w.print("{d}.{d}.{d}.{d}/{d}", .{ c.bytes[0], c.bytes[1], c.bytes[2], c.bytes[3], c.prefix }),
            .ip6 => {
                const address: std.Io.net.Ip6Address.Unresolved = .{ .bytes = c.bytes, .interface_name = null };
                try w.print("{f}/{d}", .{ address, c.prefix });
            },
        }
    }
};

pub const Host = struct {
    /// Without a trailing dot; compared case-insensitively.
    name: []const u8,
    /// `*.name`: subdomains of `name`, not `name` itself.
    subdomains: bool,

    pub fn matches(h: Host, hostname: []const u8) bool {
        const name = trimDot(hostname);
        if (!h.subdomains) return std.ascii.eqlIgnoreCase(name, h.name);
        return name.len > h.name.len + 1 and name[name.len - h.name.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(name[name.len - h.name.len ..], h.name);
    }
};

pub const Ports = struct {
    first: u16,
    last: u16,

    pub fn contains(p: Ports, port: u16) bool {
        return p.first <= port and port <= p.last;
    }
};

pub const Rule = union(enum) {
    cidr: Cidr,
    host: Host,
    ports: Ports,

    /// `port:N`, `port:N-M`, an IP address or CIDR, or a hostname / `*.domain`. The result may
    /// point into `text`, so `text` must outlive it.
    pub fn parse(text: []const u8) error{InvalidRule}!Rule {
        if (std.mem.startsWith(u8, text, "port:")) {
            const spec = text["port:".len..];
            const dash = std.mem.findScalar(u8, spec, '-');
            const first = std.fmt.parseInt(u16, spec[0 .. dash orelse spec.len], 10) catch return error.InvalidRule;
            const last = if (dash) |i| std.fmt.parseInt(u16, spec[i + 1 ..], 10) catch return error.InvalidRule else first;
            if (last < first) return error.InvalidRule;
            return .{ .ports = .{ .first = first, .last = last } };
        }
        if (Cidr.parse(text)) |cidr| return .{ .cidr = cidr } else |_| {}
        const subdomains = std.mem.startsWith(u8, text, "*.");
        const name = trimDot(if (subdomains) text[2..] else text);
        std.Io.net.HostName.validate(name) catch return error.InvalidRule;
        return .{ .host = .{ .name = name, .subdomains = subdomains } };
    }
};

fn trimDot(name: []const u8) []const u8 {
    return if (name.len > 0 and name[name.len - 1] == '.') name[0 .. name.len - 1] else name;
}

/// Ranges denied unless an allow CIDR covers the address.
pub const default_denied = [_]Cidr{
    // IPv4 (RFC 6890 and friends).
    .lit("0.0.0.0/8"), // "this network", 0.0.0.0
    .lit("10.0.0.0/8"),
    .lit("100.64.0.0/10"), // CGNAT
    .lit("127.0.0.0/8"),
    .lit("169.254.0.0/16"), // link-local, cloud metadata (169.254.169.254)
    .lit("172.16.0.0/12"),
    .lit("192.0.0.0/24"), // IETF protocol assignments
    .lit("192.0.2.0/24"), // TEST-NET-1
    .lit("192.88.99.0/24"), // 6to4 relay anycast
    .lit("192.168.0.0/16"),
    .lit("198.18.0.0/15"), // benchmarking
    .lit("198.51.100.0/24"), // TEST-NET-2
    .lit("203.0.113.0/24"), // TEST-NET-3
    .lit("224.0.0.0/4"), // multicast
    .lit("240.0.0.0/4"), // reserved, 255.255.255.255
    // IPv6 (the mapped and NAT64 forms are judged as IPv4 before these apply).
    .lit("::/96"), // unspecified, loopback ::1, IPv4-compatible
    .lit("0:0:0:0:ffff:0:0:0/96"), // IPv4-translated (SIIT)
    .lit("64:ff9b:1::/48"), // local-use NAT64
    .lit("100::/64"), // discard
    .lit("2001::/23"), // IETF protocol assignments, Teredo (2001::/32)
    .lit("2001:db8::/32"), // documentation
    .lit("2002::/16"), // 6to4
    .lit("3fff::/20"), // documentation
    .lit("5f00::/16"), // SRv6 SIDs
    .lit("fc00::/7"), // unique local
    .lit("fe80::/10"), // link-local
    .lit("fec0::/10"), // site-local (deprecated)
    .lit("ff00::/8"), // multicast
};

pub const default_denied_ports = [_]Ports{.{ .first = 25, .last = 25 }};

pub const Policy = struct {
    allow: []const Rule = &.{},
    deny: []const Rule = &.{},
    /// Only destinations the allow rules match: the addresses an allow CIDR or host rule
    /// matches, the ports an allow port rule names (each kind only if there are rules of it;
    /// see the top of the file).
    allow_only: bool = false,
    /// `--deny-local-nets`: denied like the default ranges.
    local: ?*LocalNets = null,

    pub fn allowsPort(p: *const Policy, port: u16) bool {
        if (p.deniesPort(port)) return false;
        for (p.allow) |rule| if (rule == .ports and rule.ports.contains(port)) return true;
        if (p.restrictsPorts()) return false;
        for (default_denied_ports) |ports| if (ports.contains(port)) return false;
        return true;
    }

    /// Whether a deny rule names `port`.
    pub fn deniesPort(p: *const Policy, port: u16) bool {
        for (p.deny) |rule| if (rule == .ports and rule.ports.contains(port)) return true;
        return false;
    }

    /// Whether only the ports allow rules name are allowed: `allow_only` with allow port rules.
    pub fn restrictsPorts(p: *const Policy) bool {
        return p.allow_only and p.hasAllow(.ports);
    }

    /// Whether only the addresses allow CIDRs and hostnames match are allowed: `allow_only`,
    /// unless its allow rules are all port rules.
    pub fn restrictsAddresses(p: *const Policy) bool {
        return p.allow_only and (p.hasAllow(.cidr) or p.hasAllow(.host) or !p.hasAllow(.ports));
    }

    fn hasAllow(p: *const Policy, kind: std.meta.Tag(Rule)) bool {
        for (p.allow) |rule| if (rule == kind) return true;
        return false;
    }

    /// Checks a requested hostname before resolving it: deny host rules, and when the addresses
    /// are restricted whether an allow host rule matches (see `allowsAddress`).
    pub fn allowsHost(p: *const Policy, hostname: []const u8) bool {
        for (p.deny) |rule| if (rule == .host and rule.host.matches(hostname)) return false;
        return !p.restrictsAddresses() or p.hostAllowed(hostname);
    }

    /// Whether an allow host rule matches `hostname`.
    pub fn hostAllowed(p: *const Policy, hostname: []const u8) bool {
        for (p.allow) |rule| if (rule == .host and rule.host.matches(hostname)) return true;
        return false;
    }

    /// Checks one address a destination resolved to (or the IP literal the client asked for).
    /// `named` is whether the client asked for a hostname an allow host rule matches, which
    /// matters only when the addresses are restricted (`allow_only`).
    pub fn allowsAddress(p: *const Policy, address: IpAddress, named: bool) bool {
        const family: IpAddress.Family, const bytes: []const u8 = switch (address) {
            .ip4 => |*a| .{ .ip4, &a.bytes },
            .ip6 => |*a| if (embeddedIp4(&a.bytes)) |v4| .{ .ip4, v4 } else .{ .ip6, &a.bytes },
        };
        // Deny rules match the address as given and as the IPv4 it embeds.
        const raw_family = std.meta.activeTag(address);
        const raw: []const u8 = switch (address) {
            .ip4 => |*a| &a.bytes,
            .ip6 => |*a| &a.bytes,
        };
        for (p.deny) |rule| if (rule == .cidr and
            (rule.cidr.contains(raw_family, raw) or rule.cidr.contains(family, bytes))) return false;
        for (p.allow) |rule| if (rule == .cidr and
            (rule.cidr.contains(raw_family, raw) or rule.cidr.contains(family, bytes))) return true;
        for (default_denied) |cidr| if (cidr.contains(family, bytes)) return false;
        if (p.local) |local| if (local.contains(family, bytes)) return false;
        return !p.restrictsAddresses() or named;
    }
};

/// The IPv4 address inside an IPv4-mapped (`::ffff:0:0/96`) or NAT64 (`64:ff9b::/96`) address.
fn embeddedIp4(bytes: *const [16]u8) ?*const [4]u8 {
    const mapped = [_]u8{0} ** 10 ++ [_]u8{ 0xff, 0xff };
    const nat64 = [_]u8{ 0x00, 0x64, 0xff, 0x9b } ++ [_]u8{0} ** 8;
    if (std.mem.eql(u8, bytes[0..12], &mapped) or std.mem.eql(u8, bytes[0..12], &nat64)) return bytes[12..16];
    return null;
}

const testing = std.testing;

fn ip(text: []const u8) IpAddress {
    return IpAddress.parse(text, 0) catch unreachable;
}

test "every default-denied range" {
    const p: Policy = .{};
    const denied = [_][]const u8{
        "0.0.0.0",          "0.1.2.3",                "10.0.0.1",           "10.255.255.255",
        "100.64.0.1",       "100.127.255.254",        "127.0.0.1",          "127.255.0.1",
        "169.254.169.254",  "169.254.0.1",            "172.16.0.1",         "172.31.255.255",
        "192.0.0.8",        "192.0.2.1",              "192.88.99.1",        "192.168.1.1",
        "198.18.0.1",       "198.19.255.255",         "198.51.100.7",       "203.0.113.9",
        "224.0.0.1",        "239.255.255.250",        "240.0.0.1",          "255.255.255.255",
        "::",               "::1",                    "::7f00:1",           "0:0:0:0:ffff:0:a00:1",
        "64:ff9b:1::1",     "100::1",                 "2001::1",            "2001:0:4136:e378::1",
        "2001:db8::1",      "2002:c000:0204::1",      "3fff::1",            "5f00::1",
        "fc00::1",          "fd12:3456::1",           "fe80::1",            "febf::1",
        "fec0::1",          "ff02::1",                "ff05::1:3",
        // IPv4-mapped and NAT64 addresses are judged as their IPv4 address.
                 "::ffff:127.0.0.1",
        "::ffff:10.0.0.1",  "::ffff:169.254.169.254", "::ffff:192.168.0.1", "64:ff9b::7f00:1",
        "64:ff9b::a01:203",
    };
    for (denied) |text| {
        if (p.allowsAddress(ip(text), false)) {
            std.debug.print("{s} allowed\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
    const allowed = [_][]const u8{
        "1.1.1.1",          "8.8.8.8",              "93.184.215.14",   "100.63.255.255",
        "100.128.0.1",      "172.15.255.255",       "172.32.0.1",      "169.253.0.1",
        "192.0.1.1",        "198.20.0.1",           "223.255.255.255", "11.0.0.1",
        "2606:4700::1111",  "2001:4860:4860::8888", "2a00:1450::1",    "::ffff:1.1.1.1",
        "64:ff9b::808:808",
    };
    for (allowed) |text| {
        if (!p.allowsAddress(ip(text), false)) {
            std.debug.print("{s} denied\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
}

test "ports" {
    const p: Policy = .{};
    try testing.expect(!p.allowsPort(25));
    try testing.expect(p.allowsPort(80));
    try testing.expect(p.allowsPort(443));
    try testing.expect(p.allowsPort(587));

    const lifted: Policy = .{ .allow = &.{try Rule.parse("port:25")} };
    try testing.expect(lifted.allowsPort(25));
    const both: Policy = .{ .allow = &.{try Rule.parse("port:25")}, .deny = &.{try Rule.parse("port:20-30")} };
    try testing.expect(!both.allowsPort(25));
    try testing.expect(!both.allowsPort(20));
    try testing.expect(both.allowsPort(31));
}

test "allow and deny precedence" {
    const p: Policy = .{
        .allow = &.{ try Rule.parse("127.0.0.0/8"), try Rule.parse("10.1.0.0/16"), try Rule.parse("fd00::/8"), try Rule.parse("5.6.7.8") },
        .deny = &.{ try Rule.parse("10.1.2.0/24"), try Rule.parse("1.1.1.1"), try Rule.parse("2606:4700::/32"), try Rule.parse("5.6.7.8/32") },
    };
    // An allow CIDR lifts the default denial...
    try testing.expect(p.allowsAddress(ip("127.0.0.1"), false));
    try testing.expect(p.allowsAddress(ip("::ffff:127.0.0.1"), false));
    try testing.expect(p.allowsAddress(ip("10.1.9.9"), false));
    try testing.expect(p.allowsAddress(ip("fd12::1"), false));
    // ...only for its range...
    try testing.expect(!p.allowsAddress(ip("10.2.0.1"), false));
    try testing.expect(!p.allowsAddress(ip("::1"), false));
    // ...and deny rules win over allow rules and over the defaults' allowing.
    try testing.expect(!p.allowsAddress(ip("10.1.2.3"), false));
    try testing.expect(!p.allowsAddress(ip("5.6.7.8"), false));
    try testing.expect(!p.allowsAddress(ip("1.1.1.1"), false));
    try testing.expect(!p.allowsAddress(ip("::ffff:1.1.1.1"), false));
    try testing.expect(!p.allowsAddress(ip("2606:4700::1111"), false));
    try testing.expect(p.allowsAddress(ip("1.0.0.1"), false));

    // A deny rule for the mapped range blocks mapped addresses, not plain IPv4 ones.
    const mapped: Policy = .{ .deny = &.{try Rule.parse("0:0:0:0:0:ffff:0:0/96")} };
    try testing.expect(!mapped.allowsAddress(ip("::ffff:1.1.1.1"), false));
    try testing.expect(mapped.allowsAddress(ip("1.1.1.1"), false));
}

test "hostnames" {
    const p: Policy = .{
        .deny = &.{ try Rule.parse("evil.example"), try Rule.parse("*.tracker.example") },
    };
    try testing.expect(!p.allowsHost("evil.example"));
    try testing.expect(!p.allowsHost("EVIL.example."));
    try testing.expect(p.allowsHost("notevil.example"));
    try testing.expect(p.allowsHost("tracker.example"));
    try testing.expect(!p.allowsHost("a.tracker.example"));
    try testing.expect(!p.allowsHost("a.b.tracker.example"));
    try testing.expect(p.allowsHost("atracker.example"));

    // Allow-only: a matching name is required, and it doesn't lift the address checks.
    const only: Policy = .{
        .allow_only = true,
        .allow = &.{ try Rule.parse("example.com"), try Rule.parse("93.184.0.0/16") },
    };
    try testing.expect(only.allowsHost("example.com"));
    try testing.expect(!only.allowsHost("example.org"));
    try testing.expect(only.allowsAddress(ip("1.2.3.4"), true));
    try testing.expect(!only.allowsAddress(ip("1.2.3.4"), false));
    try testing.expect(only.allowsAddress(ip("93.184.215.14"), false));
    // example.com pointed at 127.0.0.1 or the metadata endpoint stays blocked.
    try testing.expect(!only.allowsAddress(ip("127.0.0.1"), true));
    try testing.expect(!only.allowsAddress(ip("169.254.169.254"), true));
    // So does a name without allow_only.
    const open: Policy = .{ .allow = &.{try Rule.parse("localhost")} };
    try testing.expect(!open.allowsAddress(ip("127.0.0.1"), open.hostAllowed("localhost")));
}

test "allow-only with port rules: the ports alone, or the ports and the addresses" {
    // Web, DNS and ssh to any public address: the ports are restricted, the addresses keep the
    // defaults (no private ones).
    const web: Policy = .{
        .allow_only = true,
        .allow = &.{ try Rule.parse("port:22"), try Rule.parse("port:53"), try Rule.parse("port:80"), try Rule.parse("port:443") },
    };
    try testing.expect(web.restrictsPorts() and !web.restrictsAddresses());
    for ([_]u16{ 22, 53, 80, 443 }) |port| try testing.expect(web.allowsPort(port));
    for ([_]u16{ 0, 21, 25, 81, 8080, 6667, 65535 }) |port| try testing.expect(!web.allowsPort(port));
    try testing.expect(web.allowsHost("example.com"));
    try testing.expect(web.allowsAddress(ip("1.1.1.1"), false));
    try testing.expect(web.allowsAddress(ip("2606:4700::1111"), false));
    for ([_][]const u8{ "127.0.0.1", "10.0.0.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "::1", "fd00::1", "::ffff:192.168.0.1" }) |text|
        try testing.expect(!web.allowsAddress(ip(text), false));
    // Deny rules still win.
    const denied: Policy = .{ .allow_only = true, .allow = web.allow, .deny = &.{ try Rule.parse("port:22"), try Rule.parse("evil.example") } };
    try testing.expect(!denied.allowsPort(22));
    try testing.expect(denied.allowsPort(443));
    try testing.expect(!denied.allowsHost("evil.example"));
    // Without allow-only the same rules only lift port denials and restrict nothing.
    const open: Policy = .{ .allow = web.allow };
    try testing.expect(!open.restrictsPorts() and !open.restrictsAddresses());
    try testing.expect(open.allowsPort(8080));
    try testing.expect(!open.allowsPort(25));
    // An allowed port lifts the default denial of port 25.
    const smtp: Policy = .{ .allow_only = true, .allow = &.{try Rule.parse("port:25")} };
    try testing.expect(smtp.allowsPort(25));
    try testing.expect(!smtp.allowsPort(80));

    // Ports and hosts: both restricted.
    const both: Policy = .{
        .allow_only = true,
        .allow = &.{ try Rule.parse("port:443"), try Rule.parse("*.example.com"), try Rule.parse("1.1.1.0/24") },
    };
    try testing.expect(both.restrictsPorts() and both.restrictsAddresses());
    try testing.expect(both.allowsPort(443));
    try testing.expect(!both.allowsPort(80));
    try testing.expect(both.allowsHost("www.example.com"));
    try testing.expect(!both.allowsHost("example.org"));
    try testing.expect(both.allowsAddress(ip("1.1.1.1"), false));
    try testing.expect(!both.allowsAddress(ip("8.8.8.8"), false));
    try testing.expect(both.allowsAddress(ip("8.8.8.8"), true));

    // Allow-only with no allow rules at all allows nothing, as before.
    const nothing: Policy = .{ .allow_only = true };
    try testing.expect(nothing.restrictsAddresses() and !nothing.restrictsPorts());
    try testing.expect(!nothing.allowsHost("example.com"));
    try testing.expect(!nothing.allowsAddress(ip("1.1.1.1"), false));
}

test "--deny-local-nets: denied like the default ranges, in every form of the address" {
    const Fake = @import("localnets.zig").Fake;
    Fake.nets = &.{ "5.6.7.0/24", "2a02:1:2:3::/64" };
    var local: LocalNets = try .init(testing.allocator, testing.io, Fake.read);
    defer local.deinit();
    const theirs = [_][]const u8{ "5.6.7.1", "::ffff:5.6.7.1", "64:ff9b::506:701", "2a02:1:2:3::1", "2a02:1:2:3:4:5:6:7", "168.63.129.16" };
    const others = [_][]const u8{ "5.6.8.1", "::ffff:5.6.8.1", "64:ff9b::506:801", "2a02:1:2:4::1", "1.1.1.1" };

    const open: Policy = .{};
    const p: Policy = .{ .local = &local };
    for (theirs) |text| try testing.expect(open.allowsAddress(ip(text), false) and !p.allowsAddress(ip(text), false));
    for (others) |text| try testing.expect(p.allowsAddress(ip(text), false));
    try testing.expect(!p.allowsAddress(ip("10.0.0.1"), false));

    // An allow CIDR lifts it for its range, a deny rule wins over that.
    const lifted: Policy = .{
        .local = &local,
        .allow = &.{ try Rule.parse("5.6.7.0/28"), try Rule.parse("2a02:1:2:3::1") },
        .deny = &.{try Rule.parse("5.6.7.2")},
    };
    for (theirs[0..4]) |text| try testing.expect(lifted.allowsAddress(ip(text), false));
    for ([_][]const u8{ "5.6.7.2", "5.6.7.16", "2a02:1:2:3::2" }) |text| try testing.expect(!lifted.allowsAddress(ip(text), false));
    // An allowed name doesn't (it may be pointed there), nor does an allowed port.
    const named: Policy = .{ .local = &local, .allow_only = true, .allow = &.{ try Rule.parse("example.com"), try Rule.parse("port:443") } };
    for (theirs) |text| try testing.expect(!named.allowsAddress(ip(text), true));
    for (others) |text| try testing.expect(named.allowsAddress(ip(text), true));
}

test "rule parsing" {
    try testing.expectEqualDeep(Rule{ .ports = .{ .first = 25, .last = 25 } }, try Rule.parse("port:25"));
    try testing.expectEqualDeep(Rule{ .ports = .{ .first = 6660, .last = 6669 } }, try Rule.parse("port:6660-6669"));
    try testing.expectEqualDeep(Rule{ .host = .{ .name = "example.com", .subdomains = true } }, try Rule.parse("*.example.com"));
    try testing.expectEqualDeep(Rule{ .host = .{ .name = "example.com", .subdomains = false } }, try Rule.parse("example.com."));
    const cidr = (try Rule.parse("10.0.0.0/8")).cidr;
    try testing.expectEqual(8, cidr.prefix);
    try testing.expectEqual(IpAddress.Family.ip4, cidr.family);
    try testing.expectEqual(128, (try Rule.parse("::1")).cidr.prefix);
    try testing.expectEqual(0, (try Rule.parse("::/0")).cidr.prefix);
    try testing.expect((try Rule.parse("0.0.0.0/0")).cidr.contains(.ip4, &.{ 1, 2, 3, 4 }));
    try testing.expect((try Rule.parse("172.16.0.0/12")).cidr.contains(.ip4, &.{ 172, 31, 0, 1 }));
    try testing.expect(!(try Rule.parse("172.16.0.0/12")).cidr.contains(.ip4, &.{ 172, 32, 0, 1 }));

    const invalid = [_][]const u8{ "", "port:", "port:x", "port:70000", "port:30-20", "10.0.0.0/33", "::/129", "1.2.3.4/x", "bad_host", "*.", "a..b" };
    for (invalid) |text| try testing.expectError(error.InvalidRule, Rule.parse(text));
}
