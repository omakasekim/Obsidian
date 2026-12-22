//! W^X-correct executable memory.
//!
//! Code pages are never writable and executable for the running thread at
//! the same time:
//!
//! * macOS on Apple Silicon maps the region with `MAP_JIT` and flips the
//!   calling thread between write and execute access with
//!   `pthread_jit_write_protect_np`, then invalidates the instruction cache
//!   with `sys_icache_invalidate`.
//! * Every other POSIX target maps the region read/write, copies the code,
//!   then switches it to read/execute with `mprotect` (checking the result).
//!   On AArch64 the instruction cache is synchronized with `__clear_cache`.

const std = @import("std");
const builtin = @import("builtin");

pub const Strategy = enum { map_jit, mprotect };

pub const strategy: Strategy = if (builtin.os.tag.isDarwin() and builtin.cpu.arch == .aarch64) .map_jit else .mprotect;

pub const supported = switch (builtin.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos => true,
    else => false,
};

extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
extern "c" fn pthread_jit_write_protect_supported_np() c_int;
extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;
extern fn __clear_cache(start: *anyopaque, end: *anyopaque) callconv(.c) void;

pub const Error = error{ UnsupportedPlatform, ProtectionFailed, CodeTooLarge, EmptyCode } || std.posix.MMapError;

/// Largest code region `ExecMemory.reserve` and `CodePool.load` accept (1 GiB).
pub const max_capacity: usize = 1 << 30;

pub const ExecMemory = struct {
    region: []align(std.heap.page_size_min) u8,
    code_len: usize,
    /// True once the region has been switched to read/execute.
    executable: bool,

    /// Maps enough pages for `code`, copies it in and makes it executable.
    pub fn create(code: []const u8) Error!ExecMemory {
        if (code.len == 0) return error.EmptyCode;
        var self = try reserve(code.len);
        errdefer self.deinit();
        try self.update(code);
        return self;
    }

    /// Maps `capacity` bytes (rounded up to whole pages) without code yet.
    /// Capacities above `max_capacity` fail with `error.CodeTooLarge`.
    pub fn reserve(capacity: usize) Error!ExecMemory {
        if (!supported) return error.UnsupportedPlatform;
        if (capacity > max_capacity) return error.CodeTooLarge;
        const page = std.heap.pageSize();
        const size = std.mem.alignForward(usize, @max(capacity, 1), page);
        const region = switch (strategy) {
            .map_jit => try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true }, -1, 0),
            .mprotect => try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0),
        };
        return .{ .region = region, .code_len = 0, .executable = false };
    }

    /// Replaces the region's contents with `code` and leaves it executable.
    pub fn update(self: *ExecMemory, code: []const u8) Error!void {
        if (code.len > self.region.len) return error.CodeTooLarge;
        switch (strategy) {
            .map_jit => {
                pthread_jit_write_protect_np(0);
                @memcpy(self.region[0..code.len], code);
                pthread_jit_write_protect_np(1);
                sys_icache_invalidate(self.region.ptr, code.len);
            },
            .mprotect => {
                if (self.executable) try protect(self.region, .{ .READ = true, .WRITE = true });
                @memcpy(self.region[0..code.len], code);
                try protect(self.region, .{ .READ = true, .EXEC = true });
                if (builtin.cpu.arch == .aarch64 and code.len > 0) {
                    __clear_cache(self.region.ptr, self.region.ptr + code.len);
                }
            },
        }
        self.code_len = code.len;
        self.executable = true;
    }

    pub fn deinit(self: *ExecMemory) void {
        std.posix.munmap(self.region);
        self.* = undefined;
    }

    pub fn entryAddress(self: *const ExecMemory) usize {
        return @intFromPtr(self.region.ptr);
    }

    pub fn bytes(self: *const ExecMemory) []const u8 {
        return self.region[0..self.code_len];
    }
};

/// A pool of executable pages that are reused across loads, so loading a
/// function does not map and unmap memory every time.
///
/// W^X holds exactly as for `ExecMemory`:
///
/// * `map_jit`: chunks are mapped once with `MAP_JIT`. Loading copies the code
///   between `pthread_jit_write_protect_np(0)` and `(1)` and invalidates the
///   instruction cache, with no system call. Other threads keep execute
///   access to the rest of the pool. Blocks are 16-byte aligned.
/// * `mprotect`: chunks are mapped with no access. Every block is a whole
///   number of pages, and loading switches only that block's pages to
///   read/write, copies the code, then switches them to read/execute, so
///   code in other blocks is never writable and keeps running.
///
/// Released blocks go back to a free list and are merged with free
/// neighbours; on `map_jit` they are also filled with trap instructions so a
/// stale function pointer faults instead of running old code. Chunks are
/// unmapped only by `deinit`. A pool is not thread-safe: guard `load` and
/// `release` with a lock when several threads share one pool.
pub const CodePool = struct {
    gpa: std.mem.Allocator,
    chunks: std.ArrayList([]align(std.heap.page_size_min) u8) = .empty,
    free: std.ArrayList(Span) = .empty,
    chunk_size: usize,
    live_blocks: usize = 0,

    pub const default_chunk_size: usize = 256 * 1024;

    const Span = struct { chunk: u32, off: usize, len: usize };

    /// A function loaded into the pool. Valid until `release` or `deinit`.
    pub const Code = struct {
        span: Span,
        len: usize,
        addr: usize,

        pub fn entryAddress(self: Code) usize {
            return self.addr;
        }
    };

    pub fn init(gpa: std.mem.Allocator) CodePool {
        return initChunkSize(gpa, default_chunk_size);
    }

    /// `chunk_size` is rounded up to whole pages; larger loads get a chunk
    /// of their own.
    pub fn initChunkSize(gpa: std.mem.Allocator, chunk_size: usize) CodePool {
        return .{ .gpa = gpa, .chunk_size = @min(@max(chunk_size, 1), max_capacity) };
    }

    pub fn deinit(self: *CodePool) void {
        for (self.chunks.items) |chunk| std.posix.munmap(chunk);
        self.chunks.deinit(self.gpa);
        self.free.deinit(self.gpa);
        self.* = undefined;
    }

    fn granule() usize {
        return switch (strategy) {
            .map_jit => 16,
            .mprotect => std.heap.pageSize(),
        };
    }

    /// Copies `code` into a free block and makes it executable.
    pub fn load(self: *CodePool, code: []const u8) (Error || std.mem.Allocator.Error)!Code {
        if (!supported) return error.UnsupportedPlatform;
        if (code.len == 0) return error.EmptyCode;
        if (code.len > max_capacity) return error.CodeTooLarge;
        const need = std.mem.alignForward(usize, code.len, granule());
        // `release` must never fail. Free spans are separated by live blocks
        // or chunk ends, so there are at most `live + chunks` of them; reserve
        // that much for after this load (one more block, maybe one more chunk).
        try self.free.ensureTotalCapacity(self.gpa, self.live_blocks + self.chunks.items.len + 2);
        const idx = self.findFree(need) orelse try self.addChunk(need);
        const found = self.free.items[idx];
        const span: Span = .{ .chunk = found.chunk, .off = found.off, .len = need };
        if (found.len > need) {
            self.free.items[idx] = .{ .chunk = found.chunk, .off = found.off + need, .len = found.len - need };
        } else {
            _ = self.free.swapRemove(idx);
        }
        errdefer self.giveBack(span);
        const chunk = self.chunks.items[span.chunk];
        const block = chunk[span.off..][0..span.len];
        switch (strategy) {
            .map_jit => {
                pthread_jit_write_protect_np(0);
                @memcpy(block[0..code.len], code);
                pthread_jit_write_protect_np(1);
                sys_icache_invalidate(block.ptr, code.len);
            },
            .mprotect => {
                const pages: []align(std.heap.page_size_min) u8 = @alignCast(block);
                try protect(pages, .{ .READ = true, .WRITE = true });
                @memcpy(block[0..code.len], code);
                try protect(pages, .{ .READ = true, .EXEC = true });
                if (builtin.cpu.arch == .aarch64) __clear_cache(block.ptr, block.ptr + code.len);
            },
        }
        self.live_blocks += 1;
        return .{ .span = span, .len = code.len, .addr = @intFromPtr(block.ptr) };
    }

    /// Returns a block to the pool. The function must not be called again.
    pub fn release(self: *CodePool, code: Code) void {
        if (strategy == .map_jit) {
            const chunk = self.chunks.items[code.span.chunk];
            const block = chunk[code.span.off..][0..code.span.len];
            pthread_jit_write_protect_np(0);
            fillTrap(block);
            pthread_jit_write_protect_np(1);
            sys_icache_invalidate(block.ptr, block.len);
        }
        self.live_blocks -= 1;
        self.giveBack(code.span);
    }

    /// Total bytes of executable memory mapped by the pool.
    pub fn mappedBytes(self: *const CodePool) usize {
        var n: usize = 0;
        for (self.chunks.items) |c| n += c.len;
        return n;
    }

    /// Lowest-address fit: keeps live code packed at the start of the pool
    /// and hands a just-released block straight back to the next load.
    fn findFree(self: *const CodePool, need: usize) ?usize {
        var best: ?usize = null;
        for (self.free.items, 0..) |s, i| {
            if (s.len < need) continue;
            if (best) |b| {
                const o = self.free.items[b];
                if (s.chunk > o.chunk or (s.chunk == o.chunk and s.off > o.off)) continue;
            }
            best = i;
        }
        return best;
    }

    fn addChunk(self: *CodePool, need: usize) (Error || std.mem.Allocator.Error)!usize {
        const page = std.heap.pageSize();
        const size = std.mem.alignForward(usize, @max(need, self.chunk_size), page);
        try self.chunks.ensureUnusedCapacity(self.gpa, 1);
        if (self.chunks.items.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        const region = switch (strategy) {
            .map_jit => try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true }, -1, 0),
            .mprotect => try std.posix.mmap(null, size, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0),
        };
        if (strategy == .map_jit) {
            pthread_jit_write_protect_np(0);
            fillTrap(region);
            pthread_jit_write_protect_np(1);
            sys_icache_invalidate(region.ptr, region.len);
        }
        self.chunks.appendAssumeCapacity(region);
        // `load` reserved this slot.
        self.free.appendAssumeCapacity(.{ .chunk = @intCast(self.chunks.items.len - 1), .off = 0, .len = size });
        return self.free.items.len - 1;
    }

    /// Puts `span` on the free list, merging it with free neighbours.
    fn giveBack(self: *CodePool, span: Span) void {
        var s = span;
        var i: usize = 0;
        while (i < self.free.items.len) {
            const f = self.free.items[i];
            if (f.chunk == s.chunk and (f.off + f.len == s.off or s.off + s.len == f.off)) {
                s = .{ .chunk = s.chunk, .off = @min(f.off, s.off), .len = f.len + s.len };
                _ = self.free.swapRemove(i);
                continue;
            }
            i += 1;
        }
        // `load` reserved room for `live + chunks` spans.
        self.free.appendAssumeCapacity(s);
    }
};

fn fillTrap(block: []u8) void {
    switch (builtin.cpu.arch) {
        // brk #0
        .aarch64 => {
            var i: usize = 0;
            while (i + 4 <= block.len) : (i += 4) @memcpy(block[i..][0..4], &[_]u8{ 0x00, 0x00, 0x20, 0xD4 });
            @memset(block[i..], 0);
        },
        // int3
        .x86_64 => @memset(block, 0xCC),
        else => @memset(block, 0),
    }
}

fn protect(region: []align(std.heap.page_size_min) u8, prot: std.posix.PROT) Error!void {
    const rc = std.posix.system.mprotect(@ptrCast(region.ptr), region.len, prot);
    if (std.posix.errno(rc) != .SUCCESS) return error.ProtectionFailed;
}

pub const Protection = struct { read: bool, write: bool, exec: bool };

/// Reports the current protection of the page containing `addr`, or null
/// when the platform offers no way to query it.
pub fn queryProtection(io: std.Io, gpa: std.mem.Allocator, addr: usize) !?Protection {
    switch (builtin.os.tag) {
        .macos => {
            const c = std.c;
            var address: c.mach_vm_address_t = addr;
            var size: c.mach_vm_size_t = 0;
            var info: c.vm_region_basic_info_64 = undefined;
            var count: c.mach_msg_type_number_t = c.VM.REGION.BASIC_INFO_COUNT;
            var object: c.mach_port_t = 0;
            const kr = c.mach_vm_region(c.mach_task_self(), &address, &size, c.VM.REGION.BASIC_INFO_64, @ptrCast(&info), &count, &object);
            if (kr != 0 or address > addr) return null;
            return .{ .read = info.protection.READ, .write = info.protection.WRITE, .exec = info.protection.EXEC };
        },
        .linux => {
            // procfs reports a size of 0, so read it as a stream, not positionally.
            var file = try std.Io.Dir.cwd().openFile(io, "/proc/self/maps", .{});
            defer file.close(io);
            var buf: [4096]u8 = undefined;
            var reader = file.readerStreaming(io, &buf);
            const maps = try reader.interface.allocRemaining(gpa, .limited(16 << 20));
            defer gpa.free(maps);
            var lines = std.mem.splitScalar(u8, maps, '\n');
            while (lines.next()) |line| {
                var fields = std.mem.tokenizeScalar(u8, line, ' ');
                const range = fields.next() orelse continue;
                const perms = fields.next() orelse continue;
                const dash = std.mem.indexOfScalar(u8, range, '-') orelse continue;
                const lo = std.fmt.parseInt(usize, range[0..dash], 16) catch continue;
                const hi = std.fmt.parseInt(usize, range[dash + 1 ..], 16) catch continue;
                if (addr >= lo and addr < hi and perms.len >= 3) {
                    return .{ .read = perms[0] == 'r', .write = perms[1] == 'w', .exec = perms[2] == 'x' };
                }
            }
            return null;
        },
        else => return null,
    }
}

/// Whether the running thread can toggle MAP_JIT write protection.
pub fn jitWriteProtectSupported() bool {
    return strategy == .map_jit and pthread_jit_write_protect_supported_np() != 0;
}

fn nativeReturn42() []const u8 {
    return switch (builtin.cpu.arch) {
        // mov eax, 42; ret
        .x86_64 => &.{ 0xB8, 0x2A, 0x00, 0x00, 0x00, 0xC3 },
        // movz x0, #42; ret
        .aarch64 => &.{ 0x40, 0x05, 0x80, 0xD2, 0xC0, 0x03, 0x5F, 0xD6 },
        else => &.{},
    };
}

fn nativeReturn7() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => &.{ 0xB8, 0x07, 0x00, 0x00, 0x00, 0xC3 },
        .aarch64 => &.{ 0xE0, 0x00, 0x80, 0xD2, 0xC0, 0x03, 0x5F, 0xD6 },
        else => &.{},
    };
}

test "executable memory runs code and can be rewritten" {
    if (!supported or nativeReturn42().len == 0) return error.SkipZigTest;
    var mem = try ExecMemory.create(nativeReturn42());
    defer mem.deinit();
    const f: *const fn () callconv(.c) i64 = @ptrFromInt(mem.entryAddress());
    try std.testing.expectEqual(@as(i64, 42), f());
    // Rewriting must flush the instruction cache so the new code runs.
    try mem.update(nativeReturn7());
    try std.testing.expectEqual(@as(i64, 7), f());
    try std.testing.expectEqualSlices(u8, nativeReturn7(), mem.bytes());
}

test "sealed code pages are not writable" {
    if (!supported or nativeReturn42().len == 0) return error.SkipZigTest;
    var mem = try ExecMemory.create(nativeReturn42());
    defer mem.deinit();
    const queried = try queryProtection(std.testing.io, std.testing.allocator, mem.entryAddress());
    // Both supported query mechanisms must work on these systems.
    if (builtin.os.tag == .linux or builtin.os.tag == .macos) try std.testing.expect(queried != null);
    const prot = queried orelse return error.SkipZigTest;
    try std.testing.expect(prot.exec);
    switch (strategy) {
        // The page itself is RWX; the hardware enforces W^X per thread.
        .map_jit => try std.testing.expect(jitWriteProtectSupported()),
        .mprotect => try std.testing.expect(!prot.write),
    }
}

test "empty and oversized code is rejected" {
    if (!supported) return error.SkipZigTest;
    try std.testing.expectError(error.EmptyCode, ExecMemory.create(&.{}));
    var mem = try ExecMemory.reserve(16);
    defer mem.deinit();
    const big = try std.testing.allocator.alloc(u8, mem.region.len + 1);
    defer std.testing.allocator.free(big);
    try std.testing.expectError(error.CodeTooLarge, mem.update(big));
}

test "reserve rejects absurd capacities instead of crashing" {
    if (!supported) return error.SkipZigTest;
    try std.testing.expectError(error.CodeTooLarge, ExecMemory.reserve(std.math.maxInt(usize)));
    try std.testing.expectError(error.CodeTooLarge, ExecMemory.reserve(max_capacity + 1));
    var pool = CodePool.init(std.testing.allocator);
    defer pool.deinit();
    var fake: [1]u8 = .{0};
    const huge: []const u8 = @as([*]const u8, &fake)[0 .. max_capacity + 1];
    try std.testing.expectError(error.CodeTooLarge, pool.load(huge));
    try std.testing.expectError(error.EmptyCode, pool.load(&.{}));
}

test "code pool runs code, reuses released blocks and keeps W^X" {
    if (!supported or nativeReturn42().len == 0) return error.SkipZigTest;
    var pool = CodePool.init(std.testing.allocator);
    defer pool.deinit();
    const a = try pool.load(nativeReturn42());
    const b = try pool.load(nativeReturn7());
    try std.testing.expect(a.addr != b.addr);
    const fa: *const fn () callconv(.c) i64 = @ptrFromInt(a.entryAddress());
    const fb: *const fn () callconv(.c) i64 = @ptrFromInt(b.entryAddress());
    try std.testing.expectEqual(@as(i64, 42), fa());
    try std.testing.expectEqual(@as(i64, 7), fb());
    const mapped = pool.mappedBytes();
    try std.testing.expectEqual(@as(usize, 1), pool.chunks.items.len);

    // Loading into a page next to running code must not make it writable.
    if (try queryProtection(std.testing.io, std.testing.allocator, a.addr)) |prot| {
        try std.testing.expect(prot.exec);
        if (strategy == .mprotect) try std.testing.expect(!prot.write);
    }
    if (strategy == .map_jit) try std.testing.expect(jitWriteProtectSupported());

    // A released block is reused and rewritten; the neighbour still runs.
    pool.release(a);
    if (strategy == .map_jit) {
        const stale: [*]const u8 = @ptrFromInt(a.addr);
        try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x20, 0xD4 }, stale[0..4]);
    }
    const c = try pool.load(nativeReturn7());
    try std.testing.expectEqual(a.addr, c.addr);
    const fc: *const fn () callconv(.c) i64 = @ptrFromInt(c.entryAddress());
    try std.testing.expectEqual(@as(i64, 7), fc());
    try std.testing.expectEqual(@as(i64, 7), fb());
    try std.testing.expectEqual(mapped, pool.mappedBytes());
    pool.release(b);
    pool.release(c);
    try std.testing.expectEqual(@as(usize, 0), pool.live_blocks);
    // Everything merged back into one free span covering the chunk.
    try std.testing.expectEqual(@as(usize, 1), pool.free.items.len);
    try std.testing.expectEqual(mapped, pool.free.items[0].len);
}

test "code pool grows by chunks and serves oversized code" {
    if (!supported or nativeReturn42().len == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const page = std.heap.pageSize();
    var pool = CodePool.initChunkSize(gpa, page);
    defer pool.deinit();
    var loaded: std.ArrayList(CodePool.Code) = .empty;
    defer loaded.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (0..400) |_| {
        if (loaded.items.len > 0 and rnd.boolean()) {
            pool.release(loaded.swapRemove(rnd.uintLessThan(usize, loaded.items.len)));
        } else {
            const code = if (rnd.boolean()) nativeReturn42() else nativeReturn7();
            try loaded.append(gpa, try pool.load(code));
        }
        for (loaded.items) |c| {
            const f: *const fn () callconv(.c) i64 = @ptrFromInt(c.entryAddress());
            const want: i64 = if (std.mem.eql(u8, (@as([*]const u8, @ptrFromInt(c.addr)))[0..c.len], nativeReturn42())) 42 else 7;
            try std.testing.expectEqual(want, f());
        }
        // Blocks never overlap.
        for (loaded.items, 0..) |x, i| for (loaded.items[i + 1 ..]) |y| {
            try std.testing.expect(x.addr + x.span.len <= y.addr or y.addr + y.span.len <= x.addr);
        };
    }
    for (loaded.items) |c| pool.release(c);
    // A function larger than a chunk gets a chunk of its own.
    const big = try gpa.alloc(u8, 3 * page);
    defer gpa.free(big);
    @memset(big, 0);
    @memcpy(big[0..nativeReturn42().len], nativeReturn42());
    const c = try pool.load(big);
    const f: *const fn () callconv(.c) i64 = @ptrFromInt(c.entryAddress());
    try std.testing.expectEqual(@as(i64, 42), f());
    pool.release(c);
}
