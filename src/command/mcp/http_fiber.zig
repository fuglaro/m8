//! Thread-affine bounded fiber for the native HTTP continuation path.
//! Uses a finite mmap stack with inaccessible guard pages at both ends.
//! This is not a scheduler: enter/pause must stay on the owning OS thread.

const std = @import("std");
const builtin = @import("builtin");
const IoFiber = std.Io.fiber;
const page_min = std.heap.page_size_min;
const StackBytes = []align(page_min) u8;

comptime {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux)
        @compileError("http_fiber supports macOS and Linux only");
    if (builtin.cpu.arch != .aarch64 and builtin.cpu.arch != .x86_64)
        @compileError("http_fiber supports aarch64 and x86_64 only");
}

pub const Fiber = struct {
    mapping: StackBytes,
    stack: StackBytes,
    context: IoFiber.Context = undefined,
    caller_context: IoFiber.Context = undefined,
    user_context: *anyopaque,
    entry: *const fn (*anyopaque) void,
    started: bool = false,
    done: bool = false,

    /// Creates a finite stack with one inaccessible page on either side.
    pub fn init(
        stack_bytes: usize,
        user_context: *anyopaque,
        entry: *const fn (*anyopaque) void,
    ) !Fiber {
        if (stack_bytes == 0) return error.StackTooSmall;

        const page_size = std.heap.pageSize();
        if (stack_bytes > std.math.maxInt(usize) - (page_size - 1))
            return error.StackSizeOverflow;
        const usable_bytes = std.mem.alignForward(usize, stack_bytes, page_size);
        const guard_bytes = std.math.mul(usize, page_size, 2) catch return error.StackSizeOverflow;
        const mapping_bytes = std.math.add(usize, usable_bytes, guard_bytes) catch return error.StackSizeOverflow;

        const mapping = try std.posix.mmap(null, mapping_bytes, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        errdefer std.posix.munmap(mapping);
        const stack: StackBytes = @alignCast(mapping[page_size..][0..usable_bytes]);
        if (std.c.mprotect(stack.ptr, stack.len, .{ .READ = true, .WRITE = true }) != 0)
            return error.StackProtectionFailed;
        return .{
            .mapping = mapping,
            .stack = stack,
            .user_context = user_context,
            .entry = entry,
        };
    }

    /// Continue until pause() or completion. Keep this Fiber at a stable
    /// address after its first enter; initialization is deferred until here.
    pub fn enter(self: *Fiber) void {
        if (self.done) return;
        if (!self.started) {
            self.prepareContext();
            self.started = true;
        }
        switchContext(&self.caller_context, &self.context);
    }

    /// Return control to the immediate enter() caller.
    pub fn pause(self: *Fiber) void {
        switchContext(&self.context, &self.caller_context);
    }

    /// Release the mapping. Do not deinitialize a currently suspended fiber.
    pub fn deinit(self: *Fiber) void {
        if (self.mapping.len == 0) return;
        std.posix.munmap(self.mapping);
        self.mapping = self.mapping[0..0];
        self.stack = self.stack[0..0];
        self.done = true;
    }

    fn prepareContext(self: *Fiber) void {
        const end = @intFromPtr(self.stack.ptr) + self.stack.len;
        switch (builtin.cpu.arch) {
            .x86_64 => {
                // SysV function entry requires rsp % 16 == 8. The trampoline
                // reads the Fiber pointer from this initial stack slot.
                const sp = (end & ~@as(usize, 15)) - 8;
                @as(*usize, @ptrFromInt(sp)).* = @intFromPtr(self);
                self.context = .{
                    .rsp = sp,
                    .rbp = 0,
                    .rip = @intFromPtr(&fiberEntry),
                };
            },
            .aarch64 => {
                const sp = (end & ~@as(usize, 15)) - 16;
                @as(*usize, @ptrFromInt(sp)).* = @intFromPtr(self);
                self.context = .{
                    .sp = sp,
                    .fp = 0,
                    .pc = @intFromPtr(&fiberEntry),
                };
            },
            else => unreachable,
        }
    }

    fn run(self: *Fiber) noreturn {
        self.entry(self.user_context);
        self.done = true;
        switchContext(&self.context, &self.caller_context);
        unreachable;
    }
};

// The stdlib switch is inline assembly. Keep it behind a real ABI boundary:
// optimized ARM64 callers otherwise kept live pointers in LR across a switch,
// and resumed with another continuation's code address in place of that pointer.
noinline fn switchContext(old: *IoFiber.Context, new: *IoFiber.Context) void {
    // Also retain the wrapper's frame: an omitted leaf frame did not save LR
    // on the installed ARM64 compiler, despite the switch's register clobbers.
    std.mem.doNotOptimizeAway(@frameAddress());
    _ = IoFiber.contextSwitch(&.{ .old = old, .new = new });
}

fn fiberEntry() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (
            \\ movq (%%rsp), %%rdi
            \\ jmp %[run:P]
            :
            : [run] "X" (&fiberRun),
        ),
        .aarch64 => asm volatile (
            \\ ldr x0, [sp]
            \\ b %[run]
            :
            : [run] "X" (&fiberRun),
        ),
        else => unreachable,
    }
}

fn fiberRun(self: *Fiber) callconv(.c) noreturn {
    self.run();
}

test "alternating continuations preserve live pointers and call frames" {
    const State = struct {
        fiber: ?Fiber = null,
        seed: usize,
        steps: usize = 0,
        bad: bool = false,

        fn entry(ptr: *anyopaque) void {
            const state: *@This() = @ptrCast(@alignCast(ptr));
            var local = state.seed;
            for (0..32) |i| {
                local += i;
                state.steps += 1;
                std.mem.doNotOptimizeAway(&local);
                state.fiber.?.pause();
                if (state.steps != i + 1 or local < state.seed) state.bad = true;
            }
        }
    };
    var states = [_]State{ .{ .seed = 1009 }, .{ .seed = 2003 } };
    var initialized: usize = 0;
    defer for (states[0..initialized]) |*state| state.fiber.?.deinit();
    for (&states) |*state| {
        state.fiber = try Fiber.init(1024 * 1024, state, State.entry);
        initialized += 1;
    }
    for (0..32) |i| for (&states) |*state| {
        state.fiber.?.enter();
        try std.testing.expectEqual(i + 1, state.steps);
        try std.testing.expect(!state.bad);
    };
    for (&states) |*state| {
        state.fiber.?.enter();
        try std.testing.expect(state.fiber.?.done);
        try std.testing.expect(!state.bad);
    }
}
