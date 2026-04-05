const std = @import("std");
const config_mod = @import("config.zig");

pub const default_size: u32 = 1000;

pub fn histPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try config_mod.configDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/history", .{dir});
}

/// Load history entries from disk. Most recent is last.
/// Caller owns result; free with freeEntries().
pub fn load(allocator: std.mem.Allocator) ![][]u8 {
    const p = try histPath(allocator);
    defer allocator.free(p);

    const file = std.fs.openFileAbsolute(p, .{}) catch |err| switch (err) {
        error.FileNotFound => return try allocator.alloc([]u8, 0),
        else => return err,
    };
    defer file.close();

    const content = try file.readToEndAlloc(allocator, 4 * 1024 * 1024);
    defer allocator.free(content);

    var list: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (list.items) |item| allocator.free(item);
        list.deinit(allocator);
    }

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try list.append(allocator, try allocator.dupe(u8, line));
    }

    return list.toOwnedSlice(allocator);
}

pub fn freeEntries(allocator: std.mem.Allocator, entries: [][]u8) void {
    for (entries) |e| allocator.free(e);
    allocator.free(entries);
}

/// Append entry and trim history to max_size, writing back to disk.
/// Skips if identical to the last entry.
pub fn append(allocator: std.mem.Allocator, entry: []const u8, max_size: u32) !void {
    var entries = try load(allocator);
    defer freeEntries(allocator, entries);

    // Deduplicate consecutive identical entries
    if (entries.len > 0 and std.mem.eql(u8, entries[entries.len - 1], entry)) return;

    // Ensure config dir exists
    const dir = try config_mod.configDir(allocator);
    defer allocator.free(dir);
    std.fs.makeDirAbsolute(dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const p = try histPath(allocator);
    defer allocator.free(p);

    const file = try std.fs.createFileAbsolute(p, .{});
    defer file.close();

    // Keep at most (max_size - 1) existing entries so total stays within limit
    const keep: usize = if (entries.len + 1 > max_size)
        @as(usize, max_size) -| 1
    else
        entries.len;
    const start = entries.len - keep;

    var wbuf: [4096]u8 = undefined;
    var w = file.writer(&wbuf);
    const wi = &w.interface;
    for (entries[start..]) |e| {
        try wi.writeAll(e);
        try wi.writeAll("\n");
    }
    try wi.writeAll(entry);
    try wi.writeAll("\n");
    try wi.flush();
}
