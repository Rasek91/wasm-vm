//! SMP: how vCPUs on different workers (threads, all on the one shared memory) reach each other.
//!
//! Every vCPU has a `Mailbox` in the machine. Other vCPUs and devices use it to
//! - power it on (PSCI CPU_ON: `power`, `entry`, `context`);
//! - queue invalidations for it: TLB maintenance broadcast by a TLBI ...IS, and code pages
//!   another vCPU wrote (its blocks of them are stale);
//! - make it look at all that soon (`kick`): an `events` bit, its JIT code's back-edge limit
//!   (`State.limit`) set to 0 so a running region leaves at the next back edge, and, for
//!   reasons to wake up, its `wake` word set and notified. The vCPU's worker sleeps on `wake`
//!   (`Atomics.waitAsync`) while the vCPU waits for an interrupt or is off.
//!
//! The vCPU handles its events at its next dispatch step, before it takes interrupts. A TLBI
//! ...IS waits until every other vCPU that is executing guest code (`running`) has done its
//! part, so no vCPU uses a stale translation after the TLBI completes; vCPUs that don't run
//! catch up before they run again.
//!
//! Synchronization is with wasm atomics (seq_cst unless noted), `Lock` for short critical
//! sections, and the wasm wait/notify instructions (on the host: spinning and yielding, which
//! is all the tests need).

const std = @import("std");
const builtin = @import("builtin");
const State = @import("state.zig").State;
const Translations = @import("../ir/block_cache.zig").Translations;

pub const max_cpus = 8;

const is_wasm = builtin.target.cpu.arch.isWasm();

/// A full memory barrier: guest DMB and DSB, and the ordering of acquire/release accesses.
pub inline fn fence() void {
    if (is_wasm) {
        asm volatile ("atomic.fence" ::: .{ .memory = true });
    } else {
        _ = @atomicRmw(u32, &fence_word, .Add, 0, .seq_cst);
    }
}

var fence_word: u32 = 0;

// 64-bit atomics. Zig only allows pointer-sized ones on wasm32, but wasm has them there too.
const asm64 = is_wasm and @sizeOf(usize) == 4;

pub fn load64(p: *const u64) u64 {
    if (!asm64) return @atomicLoad(u64, p, .seq_cst);
    return asm volatile (
        \\local.get %[p]
        \\i64.atomic.load 0
        \\local.set %[ret]
        : [ret] "=r" (-> u64),
        : [p] "r" (p),
        : .{ .memory = true });
}

pub fn store64(p: *u64, v: u64) void {
    if (!asm64) return @atomicStore(u64, p, v, .seq_cst);
    asm volatile (
        \\local.get %[p]
        \\local.get %[v]
        \\i64.atomic.store 0
        :
        : [p] "r" (p),
          [v] "r" (v),
        : .{ .memory = true });
}

/// Stores `new` if `p.*` is `expected`; whether it did.
pub fn cmpxchg64(p: *u64, expected: u64, new: u64) bool {
    if (!asm64) return @cmpxchgStrong(u64, p, expected, new, .seq_cst, .seq_cst) == null;
    const old = asm volatile (
        \\local.get %[p]
        \\local.get %[e]
        \\local.get %[n]
        \\i64.atomic.rmw.cmpxchg 0
        \\local.set %[ret]
        : [ret] "=r" (-> u64),
        : [p] "r" (p),
          [e] "r" (expected),
          [n] "r" (new),
        : .{ .memory = true });
    return old == expected;
}

/// Sleeps while `ptr.*` is `expected`, for at most `timeout_ns` (null: no limit). May return
/// early. On the host it only yields.
pub fn wait(ptr: *const u32, expected: u32, timeout_ns: ?i64) void {
    if (!is_wasm) {
        std.Thread.yield() catch {};
        return;
    }
    const to: i64 = timeout_ns orelse -1;
    const signed_expected: i32 = @bitCast(expected);
    _ = asm volatile (
        \\local.get %[ptr]
        \\local.get %[expected]
        \\local.get %[timeout]
        \\memory.atomic.wait32 0
        \\local.set %[ret]
        : [ret] "=r" (-> u32),
        : [ptr] "r" (ptr),
          [expected] "r" (signed_expected),
          [timeout] "r" (to),
    );
}

/// Wakes the threads sleeping on `ptr` (in `wait` or JS `Atomics.wait`).
pub fn notify(ptr: *const u32) void {
    if (!is_wasm) return;
    _ = asm volatile (
        \\local.get %[ptr]
        \\local.get %[count]
        \\memory.atomic.notify 0
        \\local.set %[ret]
        : [ret] "=r" (-> u32),
        : [ptr] "r" (ptr),
          [count] "r" (@as(u32, std.math.maxInt(u32))),
    );
}

/// A mutex for short critical sections: spins first, then sleeps (0 free, 1 held, 2 held and
/// someone sleeps).
pub const Lock = extern struct {
    word: u32 = 0,

    pub fn acquire(l: *Lock) void {
        if (@cmpxchgWeak(u32, &l.word, 0, 1, .acquire, .monotonic) == null) return;
        var spins: u32 = 0;
        while (spins < 1000) : (spins += 1) {
            if (@atomicLoad(u32, &l.word, .monotonic) == 0 and
                @cmpxchgWeak(u32, &l.word, 0, 1, .acquire, .monotonic) == null) return;
            std.atomic.spinLoopHint();
        }
        while (@atomicRmw(u32, &l.word, .Xchg, 2, .acquire) != 0) wait(&l.word, 2, null);
    }

    pub fn release(l: *Lock) void {
        if (@atomicRmw(u32, &l.word, .Xchg, 0, .release) == 2) notify(&l.word);
    }
};

/// PSCI's view of a vCPU (AFFINITY_INFO numbers them so).
pub const Power = enum(u32) { on = 0, off = 1, pending = 2 };

// `Mailbox.events` bits.
/// The vCPU's interrupt lines changed (only so it leaves JIT code and polls them).
pub const event_irq = 1 << 0;
/// Invalidations are queued.
pub const event_flush = 1 << 1;
/// PSCI CPU_ON.
pub const event_power = 1 << 2;
/// The machine halts (SYSTEM_OFF, SYSTEM_RESET).
pub const event_halt = 1 << 3;
/// A device has a request for the host (vCPU 0's worker handles them).
pub const event_io = 1 << 4;

pub const Mailbox = struct {
    /// The worker sleeps on this while the vCPU has nothing to do. Reasons to wake set it to 1;
    /// the vCPU clears it when it starts running (`enter`).
    wake: u32 align(64) = 0,
    /// `event_*` bits not handled yet.
    events: u32 = 0,
    /// 1 while the vCPU's worker executes guest code: TLB broadcasts wait for it.
    running: u32 = 0,
    power: Power = .off,
    /// CPU_ON's entry point and context ID, for the vCPU to start with.
    entry: u64 = 0,
    context: u64 = 0,
    /// The vCPU's state: kicks set its JIT limit.
    state: ?*State = null,

    /// Guards the queues and `posted`.
    lock: Lock = .{},
    flushes: [max_flushes]Translations = undefined,
    n_flushes: u32 = 0,
    /// More TLB maintenance than `flushes` holds: drop all translations.
    flush_all: bool = false,
    /// Physical page numbers of code pages that were written.
    code: [max_code]u64 = undefined,
    n_code: u32 = 0,
    code_all: bool = false,
    /// Broadcast TLB maintenance posted to this vCPU, and how much of it it has done (wrapping
    /// counters; `done` is atomic).
    posted: u32 = 0,
    done: u32 = 0,

    pub const max_flushes = 16;
    pub const max_code = 8;

    /// Back to the state of a vCPU that never ran (keeps `state`).
    pub fn reset(mb: *Mailbox, power: Power) void {
        const s = mb.state;
        mb.* = .{ .power = power, .state = s };
    }

    /// Makes the vCPU handle `events` soon: its JIT code leaves at the next back edge and, if
    /// `wake_up`, its worker wakes up.
    pub fn kick(mb: *Mailbox, events: u32, wake_up: bool) void {
        _ = @atomicRmw(u32, &mb.events, .Or, events, .seq_cst);
        if (mb.state) |s| store64(&s.limit, 0);
        if (wake_up) {
            @atomicStore(u32, &mb.wake, 1, .seq_cst);
            notify(&mb.wake);
        }
    }

    /// Queues TLB maintenance for the vCPU and returns the request's number for `waitDone`.
    pub fn postFlush(mb: *Mailbox, what: Translations) u32 {
        mb.lock.acquire();
        if (mb.n_flushes == max_flushes) {
            mb.flush_all = true;
        } else {
            mb.flushes[mb.n_flushes] = what;
            mb.n_flushes += 1;
        }
        mb.posted +%= 1;
        const ticket = mb.posted;
        mb.lock.release();
        mb.kick(event_flush, false);
        return ticket;
    }

    /// Queues the invalidation of the code on physical page `page`.
    pub fn postCode(mb: *Mailbox, page: u64) void {
        mb.lock.acquire();
        if (std.mem.indexOfScalar(u64, mb.code[0..mb.n_code], page) == null) {
            if (mb.n_code == max_code) {
                mb.code_all = true;
            } else {
                mb.code[mb.n_code] = page;
                mb.n_code += 1;
            }
        }
        mb.lock.release();
        mb.kick(event_flush, false);
    }

    /// What `take` returns: the queues as they were.
    pub const Work = struct {
        flushes: [max_flushes]Translations,
        n_flushes: u32,
        flush_all: bool,
        code: [max_code]u64,
        n_code: u32,
        code_all: bool,
        ticket: u32,

        pub fn empty(w: *const Work) bool {
            return w.n_flushes == 0 and !w.flush_all and w.n_code == 0 and !w.code_all;
        }
    };

    /// Empties the queues. Call `finish(work.ticket)` once the work is done.
    pub fn take(mb: *Mailbox) Work {
        mb.lock.acquire();
        defer mb.lock.release();
        const w: Work = .{
            .flushes = mb.flushes,
            .n_flushes = mb.n_flushes,
            .flush_all = mb.flush_all,
            .code = mb.code,
            .n_code = mb.n_code,
            .code_all = mb.code_all,
            .ticket = mb.posted,
        };
        mb.n_flushes = 0;
        mb.flush_all = false;
        mb.n_code = 0;
        mb.code_all = false;
        return w;
    }

    pub fn finish(mb: *Mailbox, ticket: u32) void {
        @atomicStore(u32, &mb.done, ticket, .seq_cst);
    }

    /// Whether the TLB maintenance numbered `ticket` is done, or the vCPU doesn't run guest code
    /// (it does it before it runs again).
    pub fn caughtUp(mb: *const Mailbox, ticket: u32) bool {
        if (@atomicLoad(u32, &mb.running, .seq_cst) == 0) return true;
        const done = @atomicLoad(u32, &mb.done, .seq_cst);
        return @as(i32, @bitCast(done -% ticket)) >= 0;
    }
};

test Lock {
    var l: Lock = .{};
    l.acquire();
    try std.testing.expectEqual(1, l.word);
    l.release();
    try std.testing.expectEqual(0, l.word);

    // Four threads incrementing a plain counter under the lock.
    const Shared = struct {
        lock: Lock = .{},
        counter: u64 = 0,
        fn work(s: *@This()) void {
            for (0..20_000) |_| {
                s.lock.acquire();
                s.counter += 1;
                s.lock.release();
            }
        }
    };
    var shared: Shared = .{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.work, .{&shared});
    for (threads) |t| t.join();
    try std.testing.expectEqual(80_000, shared.counter);
}

test Mailbox {
    var s: State = .{};
    var mb: Mailbox = .{ .state = &s };
    s.limit = 1000;
    mb.kick(event_irq, true);
    try std.testing.expectEqual(0, s.limit);
    try std.testing.expectEqual(event_irq, mb.events);
    try std.testing.expectEqual(1, mb.wake);

    // Flushes queue up to the limit, then turn into "all"; code pages are kept once each.
    @atomicStore(u32, &mb.running, 1, .seq_cst);
    var ticket: u32 = 0;
    for (0..Mailbox.max_flushes + 1) |i| ticket = mb.postFlush(.{ .asid = @intCast(i) });
    mb.postCode(7);
    mb.postCode(7);
    try std.testing.expect(!mb.caughtUp(ticket));
    const w = mb.take();
    try std.testing.expectEqual(Mailbox.max_flushes, w.n_flushes);
    try std.testing.expect(w.flush_all);
    try std.testing.expectEqual(1, w.n_code);
    try std.testing.expectEqual(ticket, w.ticket);
    mb.finish(w.ticket);
    try std.testing.expect(mb.caughtUp(ticket));
    try std.testing.expect(mb.take().empty());
    // A vCPU that doesn't run is caught up by definition.
    _ = mb.postFlush(.all);
    @atomicStore(u32, &mb.running, 0, .seq_cst);
    try std.testing.expect(mb.caughtUp(mb.posted));
}
