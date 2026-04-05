const std = @import("std");
const ai = @import("ai");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        try ai.runInteractive(allocator);
        return;
    }

    // Join all args so the user doesn't need to quote multi-word descriptions
    const description = try std.mem.join(allocator, " ", args[1..]);
    defer allocator.free(description);

    try ai.run(allocator, description);
}
