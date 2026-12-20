//! Translated blocks of one vCPU, keyed by the physical address of their code, a jump cache that
//! finds them by virtual PC, and the JIT regions that run them.
//!
//! Blocks: a block is found by the physical address of its first instruction and the context it
//! was lowered in (EL, SP selection, MMU and SCTLR controls: a64/decode.zig `Context`). Blocks
//! are position independent (ir.zig), so code shared through the page cache (an executable or a
//! library in every process that maps it, at another VA and with another ASID in each) is
//! translated and compiled once. Address space switches and TLB maintenance therefore leave
//! blocks alone; only writes to their code drop them (`invalidatePage`, from the code map in
//! vm/machine.zig), whatever VA the code runs at.
//!
//! Jump cache: the dispatcher finds the block at a virtual PC through a direct-mapped cache of
//! VA → block. An entry is made from a translation of the fetch through the TLB, with the TLB
//! entry's tag (its ASID, or global), so it holds what the TLB would answer. TLB maintenance
//! drops entries (`flushJumps`) by bumping epochs instead of scanning: TLBI by VA those of the
//! 2 MiB of VA around it (by a hash, and the entries from larger mappings of that VA half), TLBI
//! by ASID those of the ASID (by its low 8 bits), so a process's TLBIs leave the kernel's and
//! the other processes' entries alone.
//!
//! Storage: fixed size, without an allocator. Blocks and their ops are appended to arrays, and
//! dropped blocks stay there (dead) until the arrays are full. Then the blocks that were not
//! dispatched since the last time go and the rest is compacted (`evict`), or all blocks go if
//! that would free too little (`dropBlocks`). Entries stay valid until the next `builder`,
//! `reset` or invalidation, so callers must not keep them across translations; `generation`
//! changes whenever blocks are dropped.
//!
//! A JIT region is one wasm function that runs a batch of blocks (jit/module.zig). Every block
//! that is part of a region points at it with its entry index into the function, so the
//! dispatcher can enter the region at any of its blocks. All blocks of a region share their
//! context. A region is compiled for the VAs its blocks had then (its frame) and runs them at
//! those VAs plus the distance it is entered at (`Jump.delta`). Its blocks lie on up to
//! `max_region_pages` pages, and the region only branches to a block on another page if that
//! page is mapped at the same distance too (`Jump.mask`, checked when the jump cache entry is
//! made, and again after TLB maintenance that could change a translation of its VA half:
//! `mask_epochs`). Region ids are table slots: dropped regions' ids
//! are reused, and when all are taken, one that hasn't run for a while gives up its id (a
//! clock). A block can be part of several regions (a region copies the code of the blocks it
//! grows into) but points at one, so a region also lists the physical pages of its blocks'
//! code, and dropping a page drops every region with code on it.
//!
//! Regions outlive their blocks: evictions drop blocks (most blocks a region runs are never
//! dispatched, so they look unused) but leave the regions. An evicted block that points at a
//! live region and was entered there (`Entry.entered`) leaves a note of it (`Home`, by physical
//! address and context), so when the block is translated again it points at the region again
//! at once, instead of being interpreted up to the JIT's threshold and compiled into a new
//! region. Only writes to the code and the region clock drop regions.
//!
//! Links: JIT code goes from one region straight on to the next through a direct-mapped table
//! of VA → region entry (`Link`), which the dispatcher fills whenever it enters a region
//! (jit/emit.zig `chain`). A link holds what the jump cache entry gave then: the region, the
//! block's index in it, the distance and the page mask. It is valid while its tag is the
//! current key of its EL (`Links.keys`) with its context. EL0's key has the ASID in it. EL1's
//! doesn't: EL1 only gets links whose translations are all global (the kernel's), so they
//! survive address space switches. A key also changes with everything that could make its
//! links wrong (TLB maintenance that could reach them, dropped regions, moved blocks), which
//! drops them all at once (`dropLinks`). EL0's key also has an epoch per ASID (by its low 8
//! bits) in it, so TLB maintenance of one ASID (another process's, broadcast by another vCPU)
//! drops only its links (`dropAsidLinks`).
//!
//! Successors: the interpreter goes from a block straight on to the next one (vm/machine.zig
//! `dispatch`). The block remembers the jump cache slot of the one it went on to last time, one
//! for each way a conditional branch goes (`Entry.successor`), so that it is looked up there
//! without working out the context and the slot (`findJumpIn`), with all the checks of the jump
//! cache.

const std = @import("std");
const ir = @import("ir.zig");

pub const page_shift = 12;
const page_mask: u64 = (1 << page_shift) - 1;

/// What TLB maintenance invalidates.
pub const Translations = union(enum) {
    /// TLBI VMALLE1.
    all,
    /// TLBI ASIDE1: the non-global translations of the ASID.
    asid: u16,
    /// TLBI VAE1 (an ASID: its translations and global ones) or VAAE1 (null: any ASID), for
    /// the mapping that contains `va` (sign-extended from bit 55).
    va: struct { va: u64, asid: ?u16 },
};

pub const BlockCache = struct {
    pub const max_blocks = 65535;
    pub const max_ops = 1024 * 1024;
    /// Region ids are table slots (jit/module.zig), so this also bounds the JIT's table use
    /// (and the browser's memory for their code: about 60 KB a region). gcc's compiler keeps
    /// about 8192 busy; at 4096 the clock took ids from regions that were still running.
    pub const max_regions = 8192;
    /// A region spans at most this many guest pages (`Jump.mask` has a bit per page).
    pub const max_region_pages = 4;
    pub const jump_len = 16384;
    /// A power of two: JIT code hashes into it (`linkSlot`).
    pub const links_len = 4096;
    const link_shift: u6 = 64 - @ctz(@as(u64, links_len));
    /// Open addressing with linear probing; at least twice `max_blocks` keeps the probes short.
    /// A power of two, for the multiplicative hash.
    const map_len = std.math.ceilPowerOfTwoAssert(usize, 2 * max_blocks);
    const hash_shift: u6 = 64 - @ctz(@as(u64, map_len));
    const jump_shift: u6 = 64 - @ctz(@as(u64, jump_len));
    /// Jump cache entries are dropped by class and by a hash of the 2 MiB of VA they are in
    /// (`bucketOf`), so TLBI by VA drops about 1/`epoch_buckets` of them (and those whose
    /// mapping is larger than 2 MiB, which have a bucket of their own).
    pub const epoch_buckets = 256;
    const bucket_shift = 21;
    /// Buckets of the counting filter of the pages regions have code on.
    const filter_len = 1 << 16;
    /// Direct-mapped notes of evicted blocks' regions (`Home`). A power of two.
    pub const homes_len = 1 << 17;
    const home_shift: u6 = 64 - @ctz(@as(u64, homes_len));
    const filter_shift: u6 = 64 - @ctz(@as(u64, filter_len));

    pub const Entry = struct {
        block: ir.Block,
        /// The physical address of its first instruction.
        pa: u64,
        /// The translation context (a64/decode.zig `Context` as bits).
        ctx: u16,
        /// Interpreted executions, to find hot blocks.
        hits: u32 = 0,
        /// The region that runs this block (id + 1, 0 = none), the block's index in it, and
        /// the region's serial then (the region is gone if it changed).
        region: u16 = 0,
        region_entry: u16 = 0,
        region_serial: u32 = 0,
        /// The next block on the same physical page (index + 1, 0 = none).
        next: u16 = 0,
        /// The JIT declined or failed this block: keep interpreting it.
        no_jit: bool = false,
        /// False once the block was invalidated.
        live: bool = true,
        /// Dispatched again since it was translated or since the last eviction (blocks that ran
        /// once, like most of the boot code, go first).
        used: bool = false,
        /// A region was entered at this block, by the dispatcher or a link (`keepHome`).
        entered: bool = false,
        /// The jump cache slot of the block the interpreter went on to last time (`findJumpIn`):
        /// [1] after a conditional branch that went to its `zero` target, else [0].
        successor: [2]u32 = .{ 0, 0 },

        pub fn ppage(e: *const Entry) u64 {
            return e.pa >> page_shift;
        }
    };

    pub const Region = struct {
        live: bool,
        /// Entered since the clock last passed it.
        used: bool,
        /// Changes whenever the id is handed out again.
        serial: u32,
        n_pages: u8,
        /// The physical pages (page numbers) of its blocks' code, and the VA pages (page numbers)
        /// it was compiled for there.
        pages: [max_region_pages]u64,
        vpages: [max_region_pages]u64,

        /// The index of physical page `ppage` among the region's pages.
        pub fn pageOf(r: *const Region, ppage: u64) ?u8 {
            const i = std.mem.indexOfScalar(u64, r.pages[0..r.n_pages], ppage) orelse return null;
            return @intCast(i);
        }
    };

    /// A jump cache entry: the block at `va` in context `ctx` for ASID `asid` (or any ASID if
    /// `global`), as of `epoch` of its class and bucket (and `asid_epoch` of its ASID).
    pub const Jump = struct {
        va: u64 = invalid,
        /// The block's PA and index: blocks may have gone since, so both are checked.
        pa: u64 = 0,
        entry: u16 = 0,
        ctx: u16 = 0,
        asid: u16 = 0,
        global: bool = false,
        /// The pages of the region below that are mapped at `delta` from its frame.
        mask: u8 = 0,
        epoch: u32 = 0,
        /// The region the block points at (id + 1, 0 = not looked at yet) and its serial, and
        /// the distance of this VA from the region's frame.
        region: u16 = 0,
        region_serial: u32 = 0,
        delta: u64 = 0,
        /// `BlockCache.mask_epochs` of its VA half when `mask` was worked out.
        mask_epoch: u32 = 0,
        /// Which epoch of its class it has (`BlockCache.epoch_buckets`).
        bucket: u16 = 0,
        /// The epoch of its ASID, if not global.
        asid_epoch: u32 = 0,

        /// Never a PC (they are 4-byte aligned).
        const invalid: u64 = 1;
    };

    /// Where an evicted block runs: entry `entry` of region `region` (id + 1, 0 = none) with
    /// serial `serial` (the region is gone if it changed). `key` is the block's physical address
    /// and context (`homeKey`).
    pub const Home = struct {
        key: u64 = 0,
        serial: u32 = 0,
        region: u16 = 0,
        entry: u16 = 0,
    };

    /// A block found by VA: its entry and its jump cache entry.
    pub const Found = struct { entry: *Entry, jump: *Jump };

    /// How JIT code enters the region that runs the block at `va` (jit/emit.zig reads `va` and
    /// `tag`, the engine the rest): as the dispatcher would, with the same distance and page
    /// mask (`Jump`), in the context in the low 16 bits of `tag`, under the key of its EL
    /// (`Links.keys`) in the rest.
    pub const Link = extern struct {
        va: u64 = Jump.invalid,
        /// Never matches while unused: a key's epoch is never 0.
        tag: u64 = 0,
        delta: u64 = 0,
        region: u16 = 0,
        /// The block's index in the region, and in `entries` (to mark it used).
        entry: u16 = 0,
        block: u16 = 0,
        mask: u8 = 0,
        _pad: u8 = 0,
    };

    /// The links of a vCPU, where its JIT code finds them (`State.links`).
    pub const Links = extern struct {
        /// What the tags of the valid links of each EL are without their context: its
        /// `link_epochs` << 32, for EL0 plus the ASID's `link_asid_epochs` there | the ASID <<
        /// 16 (`key0`).
        keys: [2]u64,
        table: [links_len]Link,
    };

    /// Entry index + 1 per slot, 0 = empty. Dead entries keep their slots until the next
    /// compaction or reset (there are never more than `max_blocks` in between).
    map: [map_len]u16,
    /// The physical pages with blocks (open addressing, 0 = empty) and the first block on each
    /// (index + 1, 0 = none).
    page_keys: [map_len]u32,
    page_heads: [map_len]u16,
    entries: [max_blocks]Entry,
    ops: [max_ops]ir.Op,
    regions: [max_regions]Region,
    /// Ids of dropped regions, for reuse.
    free_regions: [max_regions]u16,
    /// How many live regions have code on the pages of each bucket (saturating), so writes to
    /// pages without region code don't scan the regions.
    filter: [filter_len]u8,
    jumps: [jump_len]Jump,
    homes: [homes_len]Home,
    links: Links,
    /// Change whenever links of the EL may have become wrong (`dropLinks`); never 0.
    link_epochs: [2]u32,
    /// Change whenever EL0's links of the ASIDs (by their low 8 bits) may have become wrong
    /// (`dropAsidLinks`). Each epoch and their sums stay below 2^32 (`max_link_epoch`), so a key
    /// never comes round again: everything is dropped first.
    link_asid_epochs: [256]u32,
    /// EL1 has links to lower half VAs (TLB maintenance of user VAs can reach them).
    link_low: bool,
    /// The vCPU may have used translations of global pages in the lower half since everything
    /// was dropped: vm/machine.zig `translate` sets it before one is used. TLB maintenance by
    /// VA with an ASID removes those under any ASID, so it can't keep the links of other
    /// ASIDs then (a link depends on every page of its region, global or not).
    low_global: bool,
    /// The current epoch of each class of jump cache entries (non-global lower half, non-global
    /// upper half, global lower half, global upper half: `jumpClass`) by VA page bucket.
    epochs: [4][epoch_buckets + 1]u32,
    /// The epochs of the non-global jump cache entries by ASID (its low 8 bits: TLBI by ASID
    /// drops those of the ASIDs that share them too).
    asid_epochs: [256]u32,
    /// Change with the TLB maintenance that could change a translation of the lower and the
    /// upper VA half (TLBI by VA there, and of everything): the region masks (which pages of the
    /// region are mapped) of the jump cache entries in that half are from before if theirs
    /// differs (`maskCurrent`). Regions don't span the halves. TLBI by ASID needs no change: it
    /// drops the non-global entries of the ASID anyway (`asid_epochs`), and the mask of a
    /// global entry is of global translations only (`setJumpRegion`). So TLB maintenance of
    /// user VAs leaves the kernel's masks.
    mask_epochs: [2]u32,
    /// Scratch space for interpreting a block.
    values: ir.Values,
    n_blocks: u32,
    n_ops: u32,
    /// Region ids handed out so far (the rest were never used since the reset).
    n_regions: u32,
    n_free: u32,
    /// The clock hand over the region ids.
    clock: u32,
    /// Changes whenever blocks are dropped.
    generation: u32,
    counters: Counters,

    /// What happened to the blocks (for vm_stat). The owner zeroes them.
    pub const Counters = struct {
        /// All blocks dropped (or everything, regions too, for a reset of the vCPU or all code):
        /// the storage was full and eviction would have freed too little.
        resets: u64 = 0,
        /// The storage was full: the blocks not dispatched since the last time were dropped.
        evictions: u64 = 0,
        /// Invalidations that dropped blocks or regions because their code was written.
        code_writes: u64 = 0,
        /// TLB maintenance (flushes of the jump cache).
        tlbi: u64 = 0,
        /// Blocks dropped by invalidations and evictions.
        dropped: u64 = 0,
        /// Regions that gave up their id because all were taken.
        region_evictions: u64 = 0,
        /// Blocks translated again that went straight back to the region they ran in before
        /// they were evicted (`Home`).
        rehomed: u64 = 0,
        /// Lookups that missed the jump cache.
        jump_misses: u64 = 0,
    };

    /// Drops every block and region. Also initializes a fresh cache.
    pub fn reset(c: *BlockCache) void {
        @memset(&c.map, 0);
        @memset(&c.page_keys, 0);
        @memset(&c.filter, 0);
        @memset(&c.jumps, .{});
        // Region ids and serials start again.
        @memset(&c.homes, .{});
        c.epochs = @splat(@splat(1));
        c.asid_epochs = @splat(1);
        c.mask_epochs = @splat(1);
        c.resetLinks();
        c.setLinkAsid(0);
        c.low_global = false;
        c.n_blocks = 0;
        c.n_ops = 0;
        c.n_regions = 0;
        c.n_free = 0;
        c.clock = 0;
        c.generation +%= 1;
        c.counters.resets +%= 1;
    }

    // Blocks.

    /// The live block at physical address `pa` for context `ctx`.
    pub fn lookup(c: *BlockCache, pa: u64, ctx: u16) ?*Entry {
        var i = slot(pa, ctx);
        while (c.map[i] != 0) : (i = (i + 1) % map_len) {
            const e = &c.entries[c.map[i] - 1];
            if (e.pa == pa and e.ctx == ctx and e.live) {
                e.used = true;
                return e;
            }
        }
        return null;
    }

    /// True if `builder` can start a block without dropping blocks.
    pub fn hasRoom(c: *const BlockCache) bool {
        return c.n_blocks < max_blocks and max_ops - c.n_ops >= ir.max_block_ops;
    }

    /// A builder for a new block at `pc` over the free op storage. Evicts blocks first if a full
    /// block might not fit.
    pub fn builder(c: *BlockCache, pc: u64) ir.Builder {
        if (!c.hasRoom()) c.evict();
        return .init(pc, c.ops[c.n_ops..][0..ir.max_block_ops]);
    }

    /// Adds the block `b` built (from the latest `builder` call), whose code is at physical
    /// address `pa`, for context `ctx`.
    pub fn insert(c: *BlockCache, b: *const ir.Builder, pa: u64, ctx: u16) *Entry {
        const index = c.n_blocks;
        c.entries[index] = .{ .block = b.block(), .pa = pa, .ctx = ctx };
        c.n_blocks += 1;
        c.n_ops += @intCast(b.len);
        c.link(index);
        const e = &c.entries[index];
        // Evicted while its region lived on: it runs there again (a block's translation is a
        // function of its code and context, and writes to the code dropped the region).
        const key = homeKey(pa, ctx);
        const h = &c.homes[homeSlot(key)];
        if (h.region != 0 and h.key == key) {
            const r = &c.regions[h.region - 1];
            if (r.live and r.serial == h.serial) {
                e.region = h.region;
                e.region_entry = h.entry;
                e.region_serial = h.serial;
                c.counters.rehomed +%= 1;
            }
        }
        return e;
    }

    /// Notes the region block `e` runs in before the block is dropped, if the dispatcher
    /// entered the region there (the blocks a region only grew into would push those out).
    fn keepHome(c: *BlockCache, e: *Entry) void {
        if (e.region == 0 or !e.entered) return;
        const r = &c.regions[e.region - 1];
        if (!r.live or r.serial != e.region_serial) return;
        const key = homeKey(e.pa, e.ctx);
        c.homes[homeSlot(key)] = .{ .key = key, .region = e.region, .entry = e.region_entry, .serial = e.region_serial };
    }

    /// A block's physical address and context in one word: code is in RAM, which ends below
    /// 2^44 (`pageSlot`), so the instruction index fits in 42 bits; never 0.
    fn homeKey(pa: u64, ctx: u16) u64 {
        return pa >> 2 | @as(u64, ctx) << 48;
    }

    fn homeSlot(key: u64) usize {
        return @intCast((key *% 0x9e37_79b9_7f4a_7c15) >> home_shift);
    }

    /// Puts entry `index` into the map and on its page's list.
    fn link(c: *BlockCache, index: u32) void {
        const e = &c.entries[index];
        var i = slot(e.pa, e.ctx);
        while (c.map[i] != 0) i = (i + 1) % map_len;
        c.map[i] = @intCast(index + 1);
        const p = c.pageSlot(e.ppage(), true).?;
        e.next = c.page_heads[p];
        c.page_heads[p] = @intCast(index + 1);
    }

    /// The slot of physical page `ppage` in `page_keys`, added if `add`.
    fn pageSlot(c: *BlockCache, ppage: u64, add: bool) ?usize {
        // Code runs from RAM, which ends below 2^44 (so the page fits), and starts above 0.
        const key: u32 = @intCast(ppage);
        std.debug.assert(key != 0);
        var i = slot(ppage << page_shift, 0);
        while (c.page_keys[i] != key) : (i = (i + 1) % map_len) {
            if (c.page_keys[i] == 0) {
                if (!add) return null;
                c.page_keys[i] = key;
                c.page_heads[i] = 0;
                break;
            }
        }
        return i;
    }

    /// Drops every block whose code is on the physical page `ppage`, and every region with code
    /// there (the guest wrote to it).
    pub fn invalidatePage(c: *BlockCache, ppage: u64) void {
        var dropped: u64 = 0;
        if (c.pageSlot(ppage, false)) |p| {
            var k = c.page_heads[p];
            while (k != 0) {
                const e = &c.entries[k - 1];
                if (e.live) dropped += 1;
                e.live = false;
                k = e.next;
            }
            c.page_heads[p] = 0;
        }
        var regions: u32 = 0;
        if (c.filter[filterSlot(ppage)] != 0) {
            for (c.regions[0..c.n_regions], 0..) |*r, id| {
                if (r.live and r.pageOf(ppage) != null) {
                    c.dropRegion(@intCast(id));
                    c.free_regions[c.n_free] = @intCast(id);
                    c.n_free += 1;
                    regions += 1;
                }
            }
        }
        if (dropped == 0 and regions == 0) return;
        c.counters.code_writes +%= 1;
        c.counters.dropped +%= dropped;
        c.generation +%= 1;
    }

    /// Drops the blocks that were not dispatched since the last eviction and compacts the rest,
    /// or drops all blocks if that would free less than a quarter. Regions stay.
    pub fn evict(c: *BlockCache) void {
        var kept: usize = 0;
        var kept_ops: usize = 0;
        var live: u64 = 0;
        for (c.entries[0..c.n_blocks]) |*e| {
            if (!e.live) continue;
            live += 1;
            if (!e.used) continue;
            kept += 1;
            kept_ops += e.block.ops.len;
        }
        if (4 * kept > 3 * max_blocks or 4 * kept_ops > 3 * max_ops) {
            c.counters.dropped +%= live;
            return c.dropBlocks();
        }
        // Blocks only move down, in order, and so do their ops.
        var n: u32 = 0;
        var at: usize = 0;
        for (0..c.n_blocks) |i| {
            const e = c.entries[i];
            if (!e.live) continue;
            if (!e.used) {
                c.keepHome(&c.entries[i]);
                continue;
            }
            const len = e.block.ops.len;
            const from = (@intFromPtr(e.block.ops.ptr) - @intFromPtr(&c.ops)) / @sizeOf(ir.Op);
            std.mem.copyForwards(ir.Op, c.ops[at..][0..len], c.ops[from..][0..len]);
            c.entries[n] = e;
            c.entries[n].block.ops = c.ops[at..][0..len];
            c.entries[n].used = false;
            n += 1;
            at += len;
        }
        c.counters.dropped +%= live - n;
        c.n_blocks = n;
        c.n_ops = @intCast(at);
        @memset(&c.map, 0);
        @memset(&c.page_keys, 0);
        for (0..n) |i| c.link(@intCast(i));
        // Links name blocks by index.
        c.dropLinks(.{ true, true });
        c.generation +%= 1;
        c.counters.evictions +%= 1;
    }

    /// Drops every block, and leaves the regions (with notes of where their blocks were).
    fn dropBlocks(c: *BlockCache) void {
        for (c.entries[0..c.n_blocks]) |*e| if (e.live) c.keepHome(e);
        @memset(&c.map, 0);
        @memset(&c.page_keys, 0);
        @memset(&c.jumps, .{});
        c.epochs = @splat(@splat(1));
        c.asid_epochs = @splat(1);
        c.mask_epochs = @splat(1);
        c.n_blocks = 0;
        c.n_ops = 0;
        // Links name blocks by index.
        c.dropLinks(.{ true, true });
        c.generation +%= 1;
        c.counters.resets +%= 1;
    }

    fn slot(pa: u64, ctx: u16) usize {
        // Fibonacci hashing of the instruction index and the context.
        const h = ((pa >> 2) ^ @as(u64, ctx) << 44) *% 0x9e37_79b9_7f4a_7c15;
        return @intCast(h >> hash_shift);
    }

    // The jump cache.

    /// The epoch class of a jump cache entry for `va`.
    fn jumpClass(global: bool, va: u64) usize {
        return 2 * @as(usize, @intFromBool(global)) + @as(usize, @intCast(va >> 55 & 1));
    }

    fn jumpSlot(c: *BlockCache, va: u64, ctx: u16) *Jump {
        const h = ((va >> 2) ^ @as(u64, ctx) << 40) *% 0x9e37_79b9_7f4a_7c15;
        return &c.jumps[@intCast(h >> jump_shift)];
    }

    /// The block at `va` for context `ctx` and ASID `asid`, if the jump cache has it.
    pub fn findJump(c: *BlockCache, va: u64, ctx: u16, asid: u16) ?Found {
        const f = c.jumpOf(va, ctx, asid) orelse return null;
        f.entry.used = true;
        return f;
    }

    /// Like `findJump`, without marking the block as used (for check mode's report).
    pub fn peek(c: *BlockCache, va: u64, ctx: u16, asid: u16) ?*const Entry {
        const f = c.jumpOf(va, ctx, asid) orelse return null;
        return f.entry;
    }

    /// `findJump` in jump cache slot `index` (`slotOf`): the slot it looks at for `va` and `ctx`
    /// has the block if `findJump` finds it, no other slot ever does.
    pub fn findJumpIn(c: *BlockCache, index: u32, va: u64, ctx: u16, asid: u16) ?Found {
        // (Inline: the interpreter's dispatcher looks here after every block.)
        const f = @call(.always_inline, jumpIn, .{ c, &c.jumps[index], va, ctx, asid }) orelse return null;
        f.entry.used = true;
        return f;
    }

    /// The index of jump cache slot `j`.
    pub fn slotOf(c: *const BlockCache, j: *const Jump) u32 {
        return @intCast((@intFromPtr(j) - @intFromPtr(&c.jumps)) / @sizeOf(Jump));
    }

    fn jumpOf(c: *BlockCache, va: u64, ctx: u16, asid: u16) ?Found {
        return c.jumpIn(c.jumpSlot(va, ctx), va, ctx, asid);
    }

    fn jumpIn(c: *BlockCache, j: *Jump, va: u64, ctx: u16, asid: u16) ?Found {
        if (j.va != va or j.ctx != ctx or !(j.global or j.asid == asid)) return null;
        if (j.epoch != c.epochs[jumpClass(j.global, va)][j.bucket] or j.entry >= c.n_blocks) return null;
        if (!j.global and j.asid_epoch != c.asid_epochs[@as(u8, @truncate(asid))]) return null;
        const e = &c.entries[j.entry];
        if (!e.live or e.pa != j.pa or e.ctx != ctx) return null;
        return .{ .entry = e, .jump = j };
    }

    /// Records that `va` is block `e` in context `ctx`: for ASID `asid` only, or for any ASID if
    /// the translation is `global`. `shift` is log2 of the size of the translation's mapping.
    pub fn fillJump(c: *BlockCache, va: u64, ctx: u16, asid: u16, global: bool, shift: u6, e: *const Entry) Found {
        const j = c.jumpSlot(va, ctx);
        const index = (@intFromPtr(e) - @intFromPtr(&c.entries)) / @sizeOf(Entry);
        const bucket = if (shift > bucket_shift) epoch_buckets else bucketOf(va);
        j.* = .{
            .va = va,
            .pa = e.pa,
            .entry = @intCast(index),
            .ctx = ctx,
            .asid = asid,
            .global = global,
            .bucket = bucket,
            .epoch = c.epochs[jumpClass(global, va)][bucket],
            .asid_epoch = c.asid_epochs[@as(u8, @truncate(asid))],
        };
        return .{ .entry = &c.entries[index], .jump = j };
    }

    /// Records how the jump cache entry `j` enters the region of its block `e`: `delta` from
    /// the region's frame, with the region pages in `mask` mapped there, all by global
    /// translations if `global` (else they hold for ASID `asid` only).
    pub fn setJumpRegion(c: *BlockCache, j: *Jump, e: *const Entry, delta: u64, mask: u8, global: bool, asid: u16) void {
        j.region = e.region;
        j.region_serial = e.region_serial;
        j.mask_epoch = c.mask_epochs[@intCast(j.va >> 55 & 1)];
        j.delta = delta;
        j.mask = mask;
        if (j.global and !global) {
            j.global = false;
            j.asid = asid;
            j.epoch = c.epochs[jumpClass(false, j.va)][j.bucket];
            j.asid_epoch = c.asid_epochs[@as(u8, @truncate(asid))];
        }
    }

    /// The region mask of jump cache entry `j` (`setJumpRegion`) is still what the translations
    /// give: no TLB maintenance that could change them came since.
    pub fn maskCurrent(c: *const BlockCache, j: *const Jump) bool {
        return j.mask_epoch == c.mask_epochs[@intCast(j.va >> 55 & 1)];
    }

    /// TLB maintenance: drops the jump cache entries whose translations it may invalidate.
    pub fn flushJumps(c: *BlockCache, what: Translations) void {
        switch (what) {
            .all => for (0..4) |i| c.nextEpochs(i),
            .asid => |asid| c.nextEpoch(&c.asid_epochs[@as(u8, @truncate(asid))]),
            .va => |x| for ([2]bool{ false, true }) |global| {
                const epochs = &c.epochs[jumpClass(global, x.va)];
                c.nextEpoch(&epochs[bucketOf(x.va)]);
                c.nextEpoch(&epochs[epoch_buckets]);
            },
        }
        switch (what) {
            .all => for (&c.mask_epochs) |*epoch| c.nextEpoch(epoch),
            .asid => {},
            .va => |x| c.nextEpoch(&c.mask_epochs[@intCast(x.va >> 55 & 1)]),
        }
        // EL1's links are global: by ASID doesn't reach them, by VA only in their half. EL0's
        // of one ASID go alone, unless global ones could go too.
        switch (what) {
            .all => {
                c.dropLinks(.{ true, true });
                c.low_global = false;
            },
            .asid => |asid| c.dropAsidLinks(asid),
            .va => |x| {
                const upper = x.va >> 55 & 1 != 0;
                const one_asid = x.asid != null and !upper and !c.low_global;
                if (one_asid) c.dropAsidLinks(x.asid.?);
                c.dropLinks(.{ !one_asid, upper or c.link_low });
            },
        }
        c.counters.tlbi +%= 1;
    }

    /// The epoch bucket of the jump cache entries for `va` with a mapping of up to 2 MiB.
    fn bucketOf(va: u64) u16 {
        const h = (va >> bucket_shift) *% 0x9e37_79b9_7f4a_7c15;
        return @intCast(h >> (64 - @ctz(@as(u64, epoch_buckets))));
    }

    fn nextEpochs(c: *BlockCache, class: usize) void {
        for (&c.epochs[class]) |*epoch| c.nextEpoch(epoch);
    }

    fn nextEpoch(c: *BlockCache, epoch: *u32) void {
        epoch.* +%= 1;
        // Old entries could match again: drop them all.
        if (epoch.* == 0) c.dropJumps();
    }

    fn dropJumps(c: *BlockCache) void {
        @memset(&c.jumps, .{});
        c.epochs = @splat(@splat(1));
        c.asid_epochs = @splat(1);
        c.mask_epochs = @splat(1);
    }

    // Regions.

    /// The region block `e` points at, if it still exists.
    pub fn regionOf(c: *BlockCache, e: *Entry) ?u16 {
        if (e.region == 0) return null;
        const r = &c.regions[e.region - 1];
        if (r.live and r.serial == e.region_serial) return e.region - 1;
        e.region = 0;
        e.hits = 0;
        return null;
    }

    /// Hands out a region id for a new region (`commitRegion` it, or `releaseRegion` it if
    /// compiling fails): a free one, or the one of a region that didn't run for a while.
    pub fn allocRegion(c: *BlockCache) u16 {
        const id: u16 = if (c.n_free > 0) blk: {
            c.n_free -= 1;
            break :blk c.free_regions[c.n_free];
        } else if (c.n_regions < max_regions) blk: {
            c.regions[c.n_regions].serial = 0;
            c.n_regions += 1;
            break :blk @intCast(c.n_regions - 1);
        } else c.victim();
        const r = &c.regions[id];
        r.live = false;
        r.serial +%= 1;
        return id;
    }

    /// Takes a region id from a live region that hasn't run since the clock last passed it.
    fn victim(c: *BlockCache) u16 {
        while (true) {
            const id: u16 = @intCast(c.clock);
            c.clock = (c.clock + 1) % max_regions;
            const r = &c.regions[id];
            if (r.live and r.used) {
                r.used = false;
                continue;
            }
            if (r.live) {
                c.dropRegion(id);
                c.counters.region_evictions +%= 1;
            }
            return id;
        }
    }

    /// Makes region `id` live, with code on the physical `pages` and compiled for the VA pages
    /// `vpages` there.
    pub fn commitRegion(c: *BlockCache, id: u16, pages: []const u64, vpages: []const u64) void {
        const r = &c.regions[id];
        r.live = true;
        r.used = true;
        r.n_pages = @intCast(pages.len);
        @memcpy(r.pages[0..pages.len], pages);
        @memcpy(r.vpages[0..pages.len], vpages);
        for (pages) |p| {
            const f = &c.filter[filterSlot(p)];
            f.* +|= 1;
        }
    }

    /// Gives back an id from `allocRegion` that was not committed.
    pub fn releaseRegion(c: *BlockCache, id: u16) void {
        c.free_regions[c.n_free] = id;
        c.n_free += 1;
    }

    fn dropRegion(c: *BlockCache, id: u16) void {
        const r = &c.regions[id];
        r.live = false;
        c.dropLinks(.{ true, true });
        for (r.pages[0..r.n_pages]) |p| {
            const f = &c.filter[filterSlot(p)];
            // A saturated count stays (its regions are found by scanning anyway).
            if (f.* != std.math.maxInt(u8)) f.* -= 1;
        }
    }

    // Links.

    /// The link slot of `va` in context `ctx` (jit/emit.zig `chain` computes the same).
    pub fn linkSlot(va: u64, ctx: u16) usize {
        const h = ((va >> 2) ^ @as(u64, ctx) << 40) *% 0x9e37_79b9_7f4a_7c15;
        return @intCast(h >> link_shift);
    }

    /// Makes EL0's links valid for ASID `asid` (the dispatcher calls this before it enters a
    /// region: only the engine changes the ASID).
    pub fn setLinkAsid(c: *BlockCache, asid: u16) void {
        c.links.keys[0] = c.key0(asid);
    }

    /// EL0's key for ASID `asid`.
    fn key0(c: *const BlockCache, asid: u16) u64 {
        const epoch = c.link_epochs[0] + c.link_asid_epochs[@as(u8, @truncate(asid))];
        return @as(u64, epoch) << 32 | @as(u64, asid) << 16;
    }

    /// The ASID EL0's links are valid for now.
    fn linkAsid(c: *const BlockCache) u16 {
        return @truncate(c.links.keys[0] >> 16);
    }

    /// Below this, epochs and the sum of two stay below 2^32 (and above 0).
    const max_link_epoch = 1 << 31;

    /// Records that JIT code continues at `va` in context `ctx` by entering region `region` at
    /// its block `entry` (block `e`), `delta` from its frame with the pages in `mask` mapped
    /// there: what the jump cache answers now, for the current ASID (and any if `global`).
    /// Only global translations make links for EL1.
    pub fn fillLink(c: *BlockCache, va: u64, ctx: u16, global: bool, e: *const Entry, region: u16, entry: u16, delta: u64, mask: u8) void {
        const el = ctx & 1;
        if (el == 1 and !global) return;
        if (el == 1 and va >> 55 & 1 == 0) c.link_low = true;
        c.links.table[linkSlot(va, ctx)] = .{
            .va = va,
            .tag = c.links.keys[el] | ctx,
            .delta = delta,
            .region = region,
            .entry = entry,
            .block = @intCast((@intFromPtr(e) - @intFromPtr(&c.entries)) / @sizeOf(Entry)),
            .mask = mask,
        };
    }

    /// The link JIT code would take at `va` in context `ctx` (for the tests).
    pub fn findLink(c: *const BlockCache, va: u64, ctx: u16) ?*const Link {
        const l = &c.links.table[linkSlot(va, ctx)];
        if (l.va != va or l.tag != c.links.keys[ctx & 1] | ctx) return null;
        return l;
    }

    /// Invalidates the links of EL0 and/or EL1.
    fn dropLinks(c: *BlockCache, els: [2]bool) void {
        if (els[0]) {
            c.link_epochs[0] += 1;
        }
        if (els[1]) {
            c.link_epochs[1] += 1;
            c.link_low = false;
        }
        // Old keys could come round again.
        if (c.link_epochs[0] == max_link_epoch or c.link_epochs[1] == max_link_epoch) c.resetLinks();
        c.links.keys[1] = @as(u64, c.link_epochs[1]) << 32;
        c.setLinkAsid(c.linkAsid());
    }

    /// Invalidates EL0's links of ASID `asid` (and of those that share its low 8 bits).
    fn dropAsidLinks(c: *BlockCache, asid: u16) void {
        const epoch = &c.link_asid_epochs[@as(u8, @truncate(asid))];
        epoch.* += 1;
        if (epoch.* == max_link_epoch) c.resetLinks();
        c.setLinkAsid(c.linkAsid());
    }

    /// No links, and the epochs from the start (keys need setting after).
    fn resetLinks(c: *BlockCache) void {
        @memset(&c.links.table, .{});
        c.link_epochs = @splat(1);
        c.link_asid_epochs = @splat(0);
        c.links.keys[1] = 1 << 32;
        c.link_low = false;
    }

    fn filterSlot(ppage: u64) usize {
        return @intCast((ppage *% 0x9e37_79b9_7f4a_7c15) >> filter_shift);
    }
};

// Tests. Blocks at `pc` with the MMU off: VA = PA.

fn addBlock(c: *BlockCache, pa: u64, ctx: u16) *BlockCache.Entry {
    var b = c.builder(pa);
    b.exit = .{ .jump = pa + 4 };
    b.insns = 1;
    return c.insert(&b, pa, ctx);
}

test BlockCache {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();
    c.counters = .{};

    // Fill the cache completely; every block stays reachable.
    for (0..BlockCache.max_blocks) |i| {
        const pc = 0x4000_0000 + 4 * i;
        try std.testing.expectEqual(null, c.lookup(pc, 0));
        var b = c.builder(pc);
        _ = b.imm(i);
        b.exit = .{ .jump = pc + 4 };
        b.insns = 1;
        try std.testing.expectEqual(pc, c.insert(&b, pc, 0).block.pc);
    }
    for (0..BlockCache.max_blocks) |i| {
        const e = c.lookup(0x4000_0000 + 4 * i, 0).?;
        try std.testing.expectEqual(ir.Op{ .imm = i }, e.block.ops[0]);
    }
    try std.testing.expect(!c.hasRoom());

    // All of them were used since the last eviction: the next builder has to drop everything.
    _ = addBlock(c, 0x5000_0000, 0);
    try std.testing.expectEqual(1, c.counters.resets);
    try std.testing.expectEqual(null, c.lookup(0x4000_0000, 0));
    try std.testing.expect(c.lookup(0x5000_0000, 0) != null);
}

test "evict keeps the blocks dispatched since the last eviction" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();
    c.counters = .{};

    for (0..BlockCache.max_blocks) |i| {
        const pa = 0x4000_0000 + 4 * i;
        var b = c.builder(pa);
        _ = b.imm(i);
        b.exit = .{ .jump = pa + 4 };
        b.insns = 1;
        c.insert(&b, pa, 0).used = false;
    }
    // One block on each of the 64 pages runs (and the first page is written meanwhile).
    for (0..64) |k| _ = c.lookup(0x4000_0004 + 4096 * k, 0);
    c.invalidatePage(0x40000);
    const generation = c.generation;
    _ = addBlock(c, 0x5000_0000, 0);
    try std.testing.expectEqual(1, c.counters.evictions);
    try std.testing.expectEqual(0, c.counters.resets);
    try std.testing.expect(c.generation != generation);
    // 63 stay, with their ops, and then the new one.
    try std.testing.expectEqual(64, c.n_blocks);
    for (1..64) |k| {
        const e = c.lookup(0x4000_0004 + 4096 * k, 0).?;
        try std.testing.expectEqual(ir.Op{ .imm = 1024 * k + 1 }, e.block.ops[0]);
    }
    try std.testing.expectEqual(null, c.lookup(0x4000_0004, 0));
    try std.testing.expectEqual(null, c.lookup(0x4000_1008, 0));
    try std.testing.expect(c.lookup(0x5000_0000, 0) != null);
}

test "regions outlive evictions: a block translated again goes back to its region" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();
    c.counters = .{};

    // Region r runs the blocks at a (entry 3), b and g (it only grew into g); region q the one
    // at d, on page 0x41000, which the guest writes later.
    const a = 0x4000_0100;
    const b = 0x4000_0200;
    const g = 0x4000_0300;
    const d = 0x4100_0000;
    const r = c.allocRegion();
    c.commitRegion(r, &.{0x40000}, &.{0x40000});
    const q = c.allocRegion();
    c.commitRegion(q, &.{0x41000}, &.{0x41000});
    for ([_]u64{ a, b, g, d }, [_]u16{ r, r, r, q }, [_]u16{ 3, 0, 4, 1 }) |pa, id, entry| {
        const e = addBlock(c, pa, 0);
        e.region = id + 1;
        e.region_entry = entry;
        e.region_serial = c.regions[id].serial;
        e.used = false;
        e.entered = pa != g;
    }
    // b ran since; filling the cache evicts a, g and d.
    _ = c.lookup(b, 0);
    for (4..BlockCache.max_blocks) |i| _ = addBlock(c, 0x5000_0000 + 4 * i, 0);
    _ = addBlock(c, 0x6000_0000, 0);
    try std.testing.expectEqual(1, c.counters.evictions);
    try std.testing.expectEqual(null, c.lookup(a, 0));
    try std.testing.expectEqual(r, c.regionOf(c.lookup(b, 0).?));
    // Translated again, a runs in r at once; d doesn't, its region is gone.
    c.invalidatePage(0x41000);
    const again = addBlock(c, a, 0);
    try std.testing.expectEqual(r, c.regionOf(again));
    try std.testing.expectEqual(3, again.region_entry);
    try std.testing.expectEqual(null, c.regionOf(addBlock(c, d, 0)));
    // Nor g: a region was never entered there.
    try std.testing.expectEqual(null, c.regionOf(addBlock(c, g, 0)));
    // Not in another context.
    try std.testing.expectEqual(null, c.regionOf(addBlock(c, a, 1)));
    try std.testing.expectEqual(1, c.counters.rehomed);

    // All blocks used: the next builder drops all blocks, and the regions stay.
    while (c.hasRoom()) _ = addBlock(c, 0x7000_0000 + 4 * @as(u64, c.n_blocks), 0);
    for (c.entries[0..c.n_blocks]) |*e| e.used = true;
    c.lookup(b, 0).?.entered = true;
    _ = addBlock(c, 0x6000_0004, 0);
    try std.testing.expectEqual(1, c.counters.resets);
    try std.testing.expectEqual(null, c.lookup(a, 0));
    try std.testing.expectEqual(r, c.regionOf(addBlock(c, a, 0)));
    try std.testing.expectEqual(r, c.regionOf(addBlock(c, b, 0)));
    // A reset drops the regions and their notes.
    c.reset();
    try std.testing.expectEqual(null, c.regionOf(addBlock(c, a, 0)));
}

test "invalidatePage drops the page's blocks and the regions with code there" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();
    c.counters = .{};

    const pcs = [_]u64{ 0x4000_0000, 0x4000_0100, 0x4000_1000, 0x4000_2000 };
    for (pcs) |pc| _ = addBlock(c, pc, 0);
    // Region 0 covers pages 0x40000 and 0x40001, region 1 only page 0x40002, and region 2
    // (pointed at by no block) copied the code of the block on page 0x40000 too.
    const r0 = c.allocRegion();
    c.commitRegion(r0, &.{ 0x40000, 0x40001 }, &.{ 0x40000, 0x40001 });
    const r1 = c.allocRegion();
    c.commitRegion(r1, &.{0x40002}, &.{0x40002});
    const r2 = c.allocRegion();
    c.commitRegion(r2, &.{ 0x40002, 0x40000 }, &.{ 0x40002, 0x40000 });
    for (pcs[0..3], 0..) |pc, i| {
        const e = c.lookup(pc, 0).?;
        e.region = r0 + 1;
        e.region_entry = @intCast(i);
        e.region_serial = c.regions[r0].serial;
    }
    const last = c.lookup(pcs[3], 0).?;
    last.region = r1 + 1;
    last.region_serial = c.regions[r1].serial;

    const generation = c.generation;
    c.invalidatePage(0x40000);
    try std.testing.expect(c.generation != generation);
    try std.testing.expectEqual(null, c.lookup(pcs[0], 0));
    try std.testing.expectEqual(null, c.lookup(pcs[1], 0));
    // The block on page 0x40001 stays, but its region is gone.
    try std.testing.expectEqual(null, c.regionOf(c.lookup(pcs[2], 0).?));
    try std.testing.expectEqual(r1, c.regionOf(c.lookup(pcs[3], 0).?));
    try std.testing.expect(!c.regions[r0].live and c.regions[r1].live and !c.regions[r2].live);

    // The page can be translated again, and the dropped regions' ids are reused.
    _ = addBlock(c, pcs[0], 0);
    try std.testing.expect(c.lookup(pcs[0], 0) != null);
    const again = c.allocRegion();
    try std.testing.expect(again == r0 or again == r2);
    // A write to a page without blocks or regions changes nothing.
    const g = c.generation;
    c.invalidatePage(0x50000);
    try std.testing.expectEqual(g, c.generation);
}

test "region ids: when all are taken, one that didn't run gives its id up" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();
    c.counters = .{};

    for (0..BlockCache.max_regions) |i| {
        const id = c.allocRegion();
        try std.testing.expectEqual(i, id);
        c.commitRegion(id, &.{0x40000 + i}, &.{0x40000 + i});
    }
    const e = addBlock(c, 0x4000_0000, 0);
    e.region = 1;
    e.region_serial = c.regions[0].serial;
    // Region 0 ran again, the others not: the clock passes it once and takes region 1.
    c.regions[0].used = true;
    for (c.regions[1..]) |*r| r.used = false;
    try std.testing.expectEqual(1, c.allocRegion());
    try std.testing.expectEqual(1, c.counters.region_evictions);
    try std.testing.expectEqual(0, c.regionOf(e).?);
    // The block of a region that gave its id up goes back to the interpreter.
    const id = c.allocRegion();
    try std.testing.expectEqual(2, id);
    c.regions[0].used = false;
    for (0..BlockCache.max_regions) |_| _ = c.allocRegion();
    try std.testing.expectEqual(null, c.regionOf(e));
    try std.testing.expectEqual(0, e.region);
}

test "jump cache: by VA, ASID and context; TLB maintenance by class" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();
    c.counters = .{};

    // One physical block, the same code at two VAs (ASIDs 1 and 2), and a global kernel block.
    const shared = addBlock(c, 0x4100_0000, 1);
    _ = c.fillJump(0x40_0000, 1, 1, false, 12, shared);
    _ = c.fillJump(0x7f_0000, 1, 2, false, 12, shared);
    const kernel = addBlock(c, 0x4012_3000, 3);
    _ = c.fillJump(0xffff_0000_4012_3000, 3, 0, true, 12, kernel);
    try std.testing.expectEqual(shared, c.findJump(0x40_0000, 1, 1).?.entry);
    try std.testing.expectEqual(shared, c.findJump(0x7f_0000, 1, 2).?.entry);
    try std.testing.expectEqual(null, c.findJump(0x40_0000, 1, 2)); // another ASID
    try std.testing.expectEqual(null, c.findJump(0x40_0000, 3, 1)); // another context
    try std.testing.expectEqual(kernel, c.findJump(0xffff_0000_4012_3000, 3, 9).?.entry);

    // A TLBI of a user VA drops the entries of its 2 MiB, not others; one of an ASID drops
    // that ASID's non-global ones; both keep the kernel's entry; one of a kernel VA in the same 2 MiB
    // drops it.
    c.flushJumps(.{ .va = .{ .va = 0x40_0000, .asid = 1 } });
    try std.testing.expectEqual(null, c.findJump(0x40_0000, 1, 1));
    try std.testing.expectEqual(shared, c.findJump(0x7f_0000, 1, 2).?.entry);
    try std.testing.expect(c.findJump(0xffff_0000_4012_3000, 3, 9) != null);
    _ = c.fillJump(0x40_0000, 1, 1, false, 12, shared);
    c.flushJumps(.{ .asid = 1 });
    try std.testing.expectEqual(null, c.findJump(0x40_0000, 1, 1));
    try std.testing.expect(c.findJump(0xffff_0000_4012_3000, 3, 9) != null);
    try std.testing.expectEqual(shared, c.findJump(0x7f_0000, 1, 2).?.entry); // another ASID
    c.flushJumps(.{ .asid = 2 });
    try std.testing.expectEqual(null, c.findJump(0x7f_0000, 1, 2));
    c.flushJumps(.{ .va = .{ .va = 0xffff_0000_4010_0000, .asid = null } });
    try std.testing.expectEqual(null, c.findJump(0xffff_0000_4012_3000, 3, 9));

    // An entry from a mapping larger than 2 MiB goes with a TLBI of any VA of its half.
    _ = c.fillJump(0xffff_0000_4012_3000, 3, 0, true, 30, kernel);
    c.flushJumps(.{ .va = .{ .va = 0x40_0000, .asid = 1 } });
    try std.testing.expect(c.findJump(0xffff_0000_4012_3000, 3, 9) != null);
    c.flushJumps(.{ .va = .{ .va = 0xffff_0000_7000_0000, .asid = null } });
    try std.testing.expectEqual(null, c.findJump(0xffff_0000_4012_3000, 3, 9));

    // A dropped block isn't found through a stale entry, nor is a new block in its place.
    _ = c.fillJump(0x40_0000, 1, 1, false, 12, shared);
    c.invalidatePage(0x41000);
    try std.testing.expectEqual(null, c.findJump(0x40_0000, 1, 1));
    // The blocks stayed across all the TLB maintenance: TLBIs don't drop blocks.
    try std.testing.expectEqual(kernel, c.lookup(0x4012_3000, 3).?);

    // A global entry whose region has a non-global page becomes an entry of the ASID.
    const j = c.fillJump(0xffff_0000_4012_3000, 3, 4, true, 12, kernel).jump;
    c.setJumpRegion(j, kernel, 0, 1, false, 4);
    try std.testing.expect(c.findJump(0xffff_0000_4012_3000, 3, 4) != null);
    try std.testing.expectEqual(null, c.findJump(0xffff_0000_4012_3000, 3, 5));
    c.flushJumps(.{ .asid = 4 });
    try std.testing.expectEqual(null, c.findJump(0xffff_0000_4012_3000, 3, 4));

    // Region masks: TLBI by VA makes those of its half stale, TLBI of everything all of them,
    // TLBI by ASID none (it drops the ASID's own entries).
    const k = c.fillJump(0xffff_0000_4012_3000, 3, 0, true, 12, kernel).jump;
    c.setJumpRegion(k, kernel, 0, 3, true, 0);
    const u = c.fillJump(0x40_0000, 1, 1, false, 12, shared).jump;
    c.setJumpRegion(u, shared, 0, 3, false, 1);
    try std.testing.expect(c.maskCurrent(k) and c.maskCurrent(u));
    c.flushJumps(.{ .asid = 1 });
    try std.testing.expect(c.maskCurrent(k) and c.maskCurrent(u));
    try std.testing.expectEqual(null, c.findJump(0x40_0000, 1, 1));
    c.flushJumps(.{ .va = .{ .va = 0x7000_0000, .asid = 2 } });
    try std.testing.expect(c.maskCurrent(k) and !c.maskCurrent(u));
    c.setJumpRegion(u, shared, 0, 3, false, 1);
    c.flushJumps(.{ .va = .{ .va = 0xffff_0000_7000_0000, .asid = null } });
    try std.testing.expect(!c.maskCurrent(k) and c.maskCurrent(u));
    c.setJumpRegion(k, kernel, 0, 3, true, 0);
    c.flushJumps(.all);
    try std.testing.expect(!c.maskCurrent(k) and !c.maskCurrent(u));
}

test "findJumpIn: findJump in the slot it would look at" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();
    c.counters = .{};

    const e = addBlock(c, 0x4000_0000, 0);
    const va = 0xffff_0000_0012_3000;
    const at = c.slotOf(c.fillJump(va, 0, 1, false, 12, e).jump);
    try std.testing.expectEqual(e, c.findJumpIn(at, va, 0, 1).?.entry);
    // Not for another VA, context or ASID, nor in another slot.
    try std.testing.expectEqual(null, c.findJumpIn(at, va + 4, 0, 1));
    try std.testing.expectEqual(null, c.findJumpIn(at, va, 1, 1));
    try std.testing.expectEqual(null, c.findJumpIn(at, va, 0, 2));
    try std.testing.expectEqual(null, c.findJumpIn((at + 1) % BlockCache.jump_len, va, 0, 1));
    // Nor after TLB maintenance.
    c.flushJumps(.{ .asid = 1 });
    try std.testing.expectEqual(null, c.findJumpIn(at, va, 0, 1));
}

test "links: by VA and context under the key of their EL; what drops them" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();
    c.counters = .{};

    // Contexts: bit 0 is the EL.
    const user = addBlock(c, 0x4100_0000, 0);
    const kernel = addBlock(c, 0x4012_3000, 1);
    const user_va = 0x40_0000;
    const kernel_va = 0xffff_0000_4012_3000;
    const fillUser = struct {
        fn f(cache: *BlockCache, e: *const BlockCache.Entry) void {
            cache.setLinkAsid(1);
            cache.fillLink(user_va, 0, false, e, 3, 1, 0x100, 1);
        }
    }.f;
    const fillKernel = struct {
        fn f(cache: *BlockCache, e: *const BlockCache.Entry) void {
            cache.fillLink(kernel_va, 1, true, e, 4, 0, 0, 3);
        }
    }.f;

    // EL0's hold for the ASID they were made for.
    fillUser(c, user);
    const l = c.findLink(user_va, 0).?;
    try std.testing.expectEqual(3, l.region);
    try std.testing.expectEqual(1, l.entry);
    try std.testing.expectEqual(0x100, l.delta);
    try std.testing.expectEqual(1, l.mask);
    try std.testing.expectEqual(user, &c.entries[l.block]);
    try std.testing.expectEqual(null, c.findLink(user_va, 2)); // another context
    c.setLinkAsid(2);
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    c.setLinkAsid(1);
    try std.testing.expect(c.findLink(user_va, 0) != null);

    // EL1 gets links of global translations only, which hold for any ASID.
    c.fillLink(kernel_va, 1, false, kernel, 4, 0, 0, 3);
    try std.testing.expectEqual(null, c.findLink(kernel_va, 1));
    fillKernel(c, kernel);
    c.setLinkAsid(7);
    try std.testing.expect(c.findLink(kernel_va, 1) != null);

    // TLBI by ASID or of a user VA drops EL0's links only, of a kernel VA both.
    fillUser(c, user);
    c.flushJumps(.{ .asid = 1 });
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    try std.testing.expect(c.findLink(kernel_va, 1) != null);
    fillUser(c, user);
    c.flushJumps(.{ .va = .{ .va = user_va, .asid = 1 } });
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    try std.testing.expect(c.findLink(kernel_va, 1) != null);
    fillUser(c, user);
    c.flushJumps(.{ .va = .{ .va = 0xffff_0000_4010_0000, .asid = null } });
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    try std.testing.expectEqual(null, c.findLink(kernel_va, 1));
    fillUser(c, user);
    c.flushJumps(.{ .va = .{ .va = user_va, .asid = null } });
    try std.testing.expectEqual(null, c.findLink(user_va, 0));

    // Another ASID's (by its low 8 bits) leaves them, also when it runs later; then its own go.
    fillUser(c, user);
    c.flushJumps(.{ .asid = 2 });
    c.flushJumps(.{ .va = .{ .va = user_va, .asid = 3 } });
    try std.testing.expect(c.findLink(user_va, 0) != null);
    c.setLinkAsid(2);
    c.setLinkAsid(1);
    try std.testing.expect(c.findLink(user_va, 0) != null);
    c.setLinkAsid(2);
    c.flushJumps(.{ .asid = 0x101 });
    c.setLinkAsid(1);
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    // Unless the vCPU has used translations of global pages in the lower half: TLBI by VA
    // reaches them under any ASID, and a link may depend on one even if not all of its pages
    // are global (it was filled with `global` false: a region over global and non-global
    // pages).
    c.setLinkAsid(1);
    fillUser(c, user);
    c.low_global = true;
    c.flushJumps(.{ .asid = 2 });
    try std.testing.expect(c.findLink(user_va, 0) != null);
    c.flushJumps(.{ .va = .{ .va = 0x50_0000, .asid = 2 } });
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    // TLBI of everything drops those translations too.
    c.flushJumps(.all);
    try std.testing.expect(!c.low_global);
    fillUser(c, user);
    c.flushJumps(.{ .va = .{ .va = 0x50_0000, .asid = 2 } });
    try std.testing.expect(c.findLink(user_va, 0) != null);

    // Once EL1 has a link to a lower half VA (an identity mapping), a TLBI of a user VA drops
    // EL1's links too, until they are dropped.
    c.fillLink(0x4012_3000, 1, true, kernel, 4, 0, 0, 1);
    fillKernel(c, kernel);
    c.flushJumps(.{ .va = .{ .va = user_va, .asid = 1 } });
    try std.testing.expectEqual(null, c.findLink(0x4012_3000, 1));
    try std.testing.expectEqual(null, c.findLink(kernel_va, 1));
    fillKernel(c, kernel);
    c.flushJumps(.{ .va = .{ .va = user_va, .asid = 1 } });
    try std.testing.expect(c.findLink(kernel_va, 1) != null);

    // All TLB maintenance, dropped regions and evictions (blocks move) drop all.
    fillUser(c, user);
    c.flushJumps(.all);
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    try std.testing.expectEqual(null, c.findLink(kernel_va, 1));
    const r = c.allocRegion();
    c.commitRegion(r, &.{0x41000}, &.{0x400});
    fillUser(c, user);
    fillKernel(c, kernel);
    c.invalidatePage(0x41000);
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    try std.testing.expectEqual(null, c.findLink(kernel_va, 1));
    fillKernel(c, kernel);
    c.evict();
    try std.testing.expectEqual(null, c.findLink(kernel_va, 1));

    // A link from an epoch that could come round again (after 2^31 drops) doesn't match then.
    c.reset();
    const k = addBlock(c, 0x4012_3000, 1);
    fillKernel(c, k);
    c.link_epochs[1] = BlockCache.max_link_epoch - 1;
    c.dropLinks(.{ false, true });
    try std.testing.expectEqual(1, c.link_epochs[1]);
    try std.testing.expectEqual(null, c.findLink(kernel_va, 1));
    fillKernel(c, k);
    try std.testing.expect(c.findLink(kernel_va, 1) != null);
    const u = addBlock(c, 0x4100_0000, 0);
    fillUser(c, u);
    c.link_asid_epochs[1] = BlockCache.max_link_epoch - 1;
    c.flushJumps(.{ .asid = 1 });
    try std.testing.expectEqual(0, c.link_asid_epochs[1]);
    try std.testing.expectEqual(null, c.findLink(user_va, 0));
    try std.testing.expectEqual(null, c.findLink(kernel_va, 1));
    fillUser(c, u);
    try std.testing.expect(c.findLink(user_va, 0) != null);
}
