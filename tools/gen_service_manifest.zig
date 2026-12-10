const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or (args.len - 2) % 2 != 0) {
        return error.InvalidArguments;
    }

    const out_path = args[1];
    const cwd = std.Io.Dir.cwd();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(arena);

    try out.appendSlice(
        arena,
        "pub const Entry = struct { name: []const u8, hash: [32]u8 };\n" ++
            "pub const entries = [_]Entry{\n",
    );

    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        const name = args[i];
        const bin_path = args[i + 1];
        const data = try cwd.readFileAlloc(init.io, bin_path, arena, .limited(64 * 1024 * 1024));
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});

        try out.print(arena, "    .{{ .name = \"{f}\", .hash = .{{ ", .{std.zig.fmtString(name)});
        for (digest, 0..) |b, bi| {
            const sep = if (bi + 1 < digest.len) ", " else " ";
            try out.print(arena, "0x{x:0>2}{s}", .{ b, sep });
        }
        try out.appendSlice(arena, "} },\n");
    }

    try out.appendSlice(arena, "};\n");

    try cwd.writeFile(init.io, .{
        .sub_path = out_path,
        .data = out.items,
    });
}
