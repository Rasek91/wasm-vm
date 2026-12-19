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
//! ...IS is queued for every other vCPU, and waits until each one that could still use a
//! translation it removes has done its part, so no vCPU uses a stale translation after the
//! TLBI completes (vm/machine.zig `flushAll` has the argument):
//! - vCPUs that don't execute guest code (`running`) catch up before they run again;
//! - for TLBI by ASID, and by VA with an ASID in the lower half of the VA space, vCPUs that run
//!   another address space (`space`: each publishes its ASID) catch up before they switch to
//!   that ASID, so it doesn't wait for them either. They do it at their next dispatch step, or
//!   at the switch if that comes first;
//! - the others it waits for, kicked out of their JIT code, spinning a little and then sleeping
//!   on the machine's `Doorbell`, which every vCPU rings when it has done some.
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

/// `Mailbox.space` has the ASID in its low 16 bits, and this bit if the vCPU may have
/// translations of global pages in the lower half of the VA space (TLBI by VA with an ASID
/// removes those too, whatever ASID the vCPU runs).
pub const space_low_global = 1 << 16;

pub const Mailbox = struct {
    /// The worker sleeps on this while the vCPU has nothing to do. Reasons to wake set it to 1;
    /// the vCPU clears it when it starts running (`enter`).
    wake: u32 align(64) = 0,
    /// `event_*` bits not handled yet.
    events: u32 = 0,
    /// 1 while the vCPU's worker executes guest code: TLB broadcasts wait for it.
    running: u32 = 0,
    /// The address space the vCPU runs in, for TLB broadcasts: its ASID and `space_low_global`.
    /// Only the vCPU writes it, before it runs another ASID (vm/machine.zig `publishSpace`).
    space: u32 = 0,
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
    /// counters, atomic; `posted` changes under `lock`).
    posted: u32 = 0,
    done: u32 = 0,
    /// TLBI ...IS done by this vCPU, and the other vCPUs it waited for or didn't (for vm_stat;
    /// only the vCPU writes them).
    broadcasts: u64 = 0,
    waited: u64 = 0,
    skipped: u64 = 0,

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

    /// What `postFlush` returns.
    pub const Post = struct {
        /// The request's number, for `caughtUp`.
        ticket: u32,
        /// The queue is half full: the vCPU should look at it soon (`hurry`), before it turns
        /// into dropping all translations.
        urgent: bool,
    };

    /// Queues TLB maintenance for the vCPU and sets its `event_flush` (a seq_cst read-modify-
    /// write, last). It doesn't leave its JIT code for it: `hurry` does that.
    pub fn postFlush(mb: *Mailbox, what: Translations) Post {
        mb.lock.acquire();
        if (mb.n_flushes == max_flushes) {
            mb.flush_all = true;
        } else {
            mb.flushes[mb.n_flushes] = what;
            mb.n_flushes += 1;
        }
        const ticket = mb.posted +% 1;
        @atomicStore(u32, &mb.posted, ticket, .seq_cst);
        const urgent = mb.n_flushes >= max_flushes / 2;
        mb.lock.release();
        _ = @atomicRmw(u32, &mb.events, .Or, event_flush, .seq_cst);
        return .{ .ticket = ticket, .urgent = urgent };
    }

    /// Makes the vCPU's JIT code leave at the next back edge, so it handles its events soon.
    pub fn hurry(mb: *Mailbox) void {
        if (mb.state) |s| store64(&s.limit, 0);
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

    /// Whether TLB maintenance posted to the vCPU isn't done yet (a vCPU that waits for others
    /// does its own meanwhile: they may wait for it in turn).
    pub fn flushPending(mb: *const Mailbox) bool {
        return @atomicLoad(u32, &mb.posted, .seq_cst) != @atomicLoad(u32, &mb.done, .seq_cst);
    }

    /// Whether the vCPU may still use a translation that `what` removes, so a TLBI ...IS that
    /// posted it must wait for the vCPU. Call it after `postFlush` (see vm/machine.zig
    /// `flushAll`). No: it doesn't execute guest code, or `what` only removes translations of
    /// an ASID other than the one it runs (and none of global pages it may have).
    pub fn mustWait(mb: *const Mailbox, what: Translations) bool {
        if (@atomicLoad(u32, &mb.running, .seq_cst) == 0) return false;
        const space = @atomicLoad(u32, &mb.space, .seq_cst);
        const asid: u16 = @truncate(space);
        return switch (what) {
            .all => true,
            // (Global translations stay.)
            .asid => |a| a == asid,
            // Global translations of the VA go too: the upper half has the kernel's.
            .va => |x| if (x.asid) |a|
                x.va >> 55 & 1 != 0 or space & space_low_global != 0 or a == asid
            else
                true,
        };
    }
};

/// Where vCPUs that wait for others sleep: they sleep while `seq` is unchanged, and whoever
/// may have ended a wait rings (`ring`), which changes it and wakes them, if there are any.
pub const Doorbell = extern struct {
    seq: u32 align(64) = 0,
    /// How many vCPUs are about to sleep or sleep.
    sleepers: u32 = 0,

    /// Wakes the sleepers, if any. After the change that may end their wait (seq_cst): a
    /// sleeper either sees the change after it counted itself in `sleepers`, or is counted when
    /// this looks, and then it doesn't sleep (`seq` changed) or is woken.
    pub fn ring(d: *Doorbell) void {
        if (@atomicLoad(u32, &d.sleepers, .seq_cst) == 0) return;
        _ = @atomicRmw(u32, &d.seq, .Add, 1, .seq_cst);
        notify(&d.seq);
    }

    /// Sleeps until a `ring` (or `timeout_ns`, or spuriously), unless `ready(ctx)` already
    /// holds after the sleeper counted itself.
    pub fn sleep(d: *Doorbell, ctx: anytype, comptime ready: fn (@TypeOf(ctx)) bool, timeout_ns: i64) void {
        const seq = @atomicLoad(u32, &d.seq, .seq_cst);
        _ = @atomicRmw(u32, &d.sleepers, .Add, 1, .seq_cst);
        if (!ready(ctx)) wait(&d.seq, seq, timeout_ns);
        _ = @atomicRmw(u32, &d.sleepers, .Sub, 1, .seq_cst);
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
    for (0..Mailbox.max_flushes + 1) |i| {
        const post = mb.postFlush(.{ .asid = @intCast(i) });
        try std.testing.expectEqual(i + 1 >= Mailbox.max_flushes / 2, post.urgent);
        ticket = post.ticket;
    }
    try std.testing.expect(mb.flushPending());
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
    try std.testing.expect(!mb.flushPending());
    try std.testing.expect(mb.take().empty());
    // A vCPU that doesn't run is caught up by definition.
    _ = mb.postFlush(.all);
    @atomicStore(u32, &mb.running, 0, .seq_cst);
    try std.testing.expect(mb.caughtUp(mb.posted));
}

test "Mailbox.mustWait" {
    var mb: Mailbox = .{};
    const user: u64 = 0x40_0000;
    const kernel: u64 = 0xffff_8000_0000_0000;
    // Not running: never.
    try std.testing.expect(!mb.mustWait(.all));
    @atomicStore(u32, &mb.running, 1, .seq_cst);
    mb.space = 5;
    try std.testing.expect(mb.mustWait(.all));
    try std.testing.expect(mb.mustWait(.{ .asid = 5 }));
    try std.testing.expect(!mb.mustWait(.{ .asid = 6 }));
    try std.testing.expect(mb.mustWait(.{ .va = .{ .va = user, .asid = 5 } }));
    try std.testing.expect(!mb.mustWait(.{ .va = .{ .va = user, .asid = 6 } }));
    // Any ASID, or the upper half (global kernel pages): always.
    try std.testing.expect(mb.mustWait(.{ .va = .{ .va = user, .asid = null } }));
    try std.testing.expect(mb.mustWait(.{ .va = .{ .va = kernel, .asid = 6 } }));
    // With global pages in the lower half, TLBI by VA reaches them under any ASID.
    mb.space = 5 | space_low_global;
    try std.testing.expect(mb.mustWait(.{ .va = .{ .va = user, .asid = 6 } }));
    try std.testing.expect(!mb.mustWait(.{ .asid = 6 }));
}

test Doorbell {
    // Sleeping with the condition already true returns at once (the host's `wait` only yields).
    var d: Doorbell = .{};
    d.ring();
    try std.testing.expectEqual(0, d.seq);
    const True = struct {
        fn f(_: void) bool {
            return true;
        }
    };
    d.sleep({}, True.f, 1000);
    try std.testing.expectEqual(0, d.sleepers);
    // A ring with a sleeper counted changes `seq`.
    d.sleepers = 1;
    d.ring();
    try std.testing.expectEqual(1, d.seq);
}
