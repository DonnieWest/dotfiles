//! Shows "GAME" while Kanata's game layer is active.
const std = @import("std");
const c = @import("c.zig");

const SockAddrIn = extern struct { family: u16 = 2, port: u16, addr: u32, zero: [8]u8 = @splat(0) };
extern fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern fn connect(fd: c_int, addr: *const SockAddrIn, len: u32) c_int;

fn classify(message: []const u8) ?[]const u8 {
    if (std.mem.find(u8, message, "\"new\":\"game\"") != null) return "🎮 GAME";
    if (std.mem.find(u8, message, "\"new\":") != null) return "";
    return null;
}

fn follow(port: u16, line: *c.Line) void {
    const fd = socket(2, 1, 0); // AF_INET, SOCK_STREAM
    if (fd < 0) return;
    defer _ = c.close(fd);
    const addr: SockAddrIn = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7F000001),
    };
    if (connect(fd, &addr, @sizeOf(SockAddrIn)) != 0) return;

    var buf: [4096]u8 = undefined;
    var used: usize = 0;
    while (true) {
        const n = c.read(fd, buf[used..].ptr, buf.len - used);
        if (n <= 0) return;
        used += @intCast(n);
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, buf[0..used], start, '\n')) |end| {
            if (classify(buf[start..end])) |text| line.emit(text);
            start = end + 1;
        }
        std.mem.copyForwards(u8, &buf, buf[start..used]);
        used -= start;
        if (used == buf.len) used = 0; // drop an oversized message
    }
}

pub fn run() c_int {
    const env = if (c.getenv("KANATA_PORT")) |p| std.mem.span(p) else "5829";
    const port = std.fmt.parseInt(u16, env, 10) catch return 2;

    var line: c.Line = .{};
    while (true) {
        line.emit("");
        follow(port, &line);
        line.emit("");
        _ = c.sleep(2);
    }
}

test "classifies layer changes" {
    try std.testing.expectEqualStrings("🎮 GAME", classify("{\"LayerChange\":{\"new\":\"game\"}}").?);
    try std.testing.expectEqualStrings("", classify("{\"LayerChange\":{\"new\":\"base\"}}").?);
    try std.testing.expect(classify("{}") == null);
}
