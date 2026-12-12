//! Serialize independent live diagnostic streams onto stderr.

const std = @import("std");

var busy = std.atomic.Value(bool).init(false);

pub fn lock() void {
    while (busy.swap(true, .acquire)) std.Thread.yield() catch {};
}

pub fn unlock() void {
    busy.store(false, .release);
}
