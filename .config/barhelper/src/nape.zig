//! Nape Pro orientation and active DPI over its raw HID interface.
//! Sleeps on /dev changes while the device is absent; polls it while present.
const std = @import("std");
const c = @import("c.zig");

const hid_id = "HID_ID=0003:00003434:00000440";
const usage_descriptor = "\x06\x60\xff\x09\x61"; // usage page FF60, usage 61
const icon_base: u21 = 0xE900;

extern fn inotify_init1(flags: c_int) c_int;
extern fn inotify_add_watch(fd: c_int, path: [*:0]const u8, mask: u32) c_int;
const IN_ATTRIB = 0x004; // udev applying permissions
const IN_CREATE = 0x100;
const IN_DELETE = 0x200;

fn matches(index: usize) bool {
    var path: [96]u8 = undefined;
    var data: [4096]u8 = undefined;

    const uevent = std.fmt.bufPrintSentinel(&path, "/sys/class/hidraw/hidraw{d}/device/uevent", .{index}, 0) catch return false;
    const ids = c.readFile(uevent, &data) orelse return false;
    if (std.mem.find(u8, ids, hid_id) == null) return false;

    const report = std.fmt.bufPrintSentinel(&path, "/sys/class/hidraw/hidraw{d}/device/report_descriptor", .{index}, 0) catch return false;
    const descriptor = c.readFile(report, &data) orelse return false;
    return std.mem.find(u8, descriptor, usage_descriptor) != null;
}

fn openDevice() ?c_int {
    var path: [32]u8 = undefined;
    for (0..64) |i| {
        if (!matches(i)) continue;
        const dev = std.fmt.bufPrintSentinel(&path, "/dev/hidraw{d}", .{i}, 0) catch continue;
        const fd = c.open(dev, c.O_RDWR | c.O_NONBLOCK);
        if (fd >= 0) return fd;
    }
    return null;
}

fn query(fd: c_int, command: u8, argument: u8) ?[32]u8 {
    var reply: [32]u8 = undefined;
    // Discard reports left over from earlier exchanges.
    while (c.read(fd, &reply, reply.len) > 0) {}

    // Report ID 0, then the 32-byte request.
    var request: [33]u8 = @splat(0);
    request[1] = 0xA7;
    request[2] = command;
    request[3] = argument;
    if (c.write(fd, &request, request.len) != request.len) return null;

    for (0..4) |_| {
        if (!c.readable(fd, 1000)) return null;
        const n = c.read(fd, &reply, reply.len);
        if (n < 0) return null;
        if (n >= 4 and reply[0] == 0xA7 and reply[1] == command) return reply;
    }
    return null;
}

fn format(buf: []u8, orientation: u8, dpi: u16) []const u8 {
    const step = orientation % 8;
    var icon: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(icon_base + step, &icon) catch unreachable;
    return std.fmt.bufPrint(buf, "{s} {d}° | {d} DPI", .{ icon[0..n], @as(u16, step) * 45, dpi }) catch "";
}

fn status(fd: c_int, buf: []u8) ?[]const u8 {
    const orientation = query(fd, 32, 0) orelse return null;
    const slot = query(fd, 33, 0) orelse return null;
    const dpi = query(fd, 36, slot[2]) orelse return null;
    return format(buf, orientation[2], std.mem.readInt(u16, dpi[2..4], .little));
}

pub fn run() c_int {
    const watch = inotify_init1(c.O_NONBLOCK);
    if (watch < 0 or inotify_add_watch(watch, "/dev", IN_ATTRIB | IN_CREATE | IN_DELETE) < 0) return 1;

    var line: c.Line = .{};
    var device: ?c_int = null;
    var events: [4096]u8 = undefined;
    var text: [64]u8 = undefined;

    while (true) {
        if (device == null) device = openDevice();

        if (device) |fd| {
            if (status(fd, &text)) |current| {
                line.emit(current);
            } else {
                _ = c.close(fd);
                device = null;
                line.emit("");
            }
            _ = c.sleep(1);
        } else {
            line.emit(""); // hides the block
            _ = c.readable(watch, -1);
        }
        while (c.read(watch, &events, events.len) > 0) {}
    }
}

test "formats orientation and DPI" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\u{E902} 90° | 1600 DPI", format(&buf, 10, 1600));
}
