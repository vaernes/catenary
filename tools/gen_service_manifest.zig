const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or (args.len - 2) % 2 != 0) {
        return error.InvalidArguments;
    }

    const out_path = args[1];
    const cwd = std.Io.Dir.cwd();

    var out_buf: [16384]u8 = undefined;
    var pos: usize = 0;
    const header =
        "pub const Entry = struct { name: []const u8, hash: [32]u8 };\n" ++
        "pub const entries = [_]Entry{\n";
    @memcpy(out_buf[pos..][0..header.len], header);
    pos += header.len;

    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        const name = args[i];
        const bin_path = args[i + 1];
        const data = try cwd.readFileAlloc(init.io, bin_path, arena, .limited(64 * 1024 * 1024));
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});

        const entry_head = try std.fmt.bufPrint(out_buf[pos..], "    .{{ .name = \"{s}\", .hash = .{{ ", .{name});
        pos += entry_head.len;
        for (digest, 0..) |b, bi| {
            const sep = if (bi + 1 < digest.len) ", " else " ";
            const byte_txt = try std.fmt.bufPrint(out_buf[pos..], "0x{x:0>2}{s}", .{ b, sep });
            pos += byte_txt.len;
        }
        const entry_tail = "} },\n";
        @memcpy(out_buf[pos..][0..entry_tail.len], entry_tail);
        pos += entry_tail.len;
    }

    const footer = "};\n";
    @memcpy(out_buf[pos..][0..footer.len], footer);
    pos += footer.len;

    try cwd.writeFile(init.io, .{
        .sub_path = out_path,
        .data = out_buf[0..pos],
    });
}
