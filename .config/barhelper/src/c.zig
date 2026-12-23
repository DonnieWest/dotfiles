//! The few libc calls the helper needs, plus change-only line output.
const std = @import("std");

pub const PR_SET_PDEATHSIG: c_int = 1;
pub const SIGTERM: c_ulong = 15;
pub const O_RDONLY: c_int = 0;
pub const O_WRONLY: c_int = 1;
pub const O_RDWR: c_int = 2;
pub const O_CREAT: c_int = 0o100;
pub const O_EXCL: c_int = 0o200;
pub const O_NONBLOCK: c_int = 0o4000;
pub const POLLIN: c_short = 1;

pub const PollFd = extern struct { fd: c_int, events: c_short, revents: c_short = 0 };

pub extern fn prctl(option: c_int, ...) c_int;
pub extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
pub extern fn close(fd: c_int) c_int;
pub extern fn read(fd: c_int, buf: [*]u8, len: usize) isize;
pub extern fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
pub extern fn poll(fds: [*]PollFd, n: c_ulong, timeout_ms: c_int) c_int;
pub extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
pub extern fn sleep(seconds: c_uint) c_uint;

/// Wait until `fd` is readable. A negative timeout blocks forever.
pub fn readable(fd: c_int, timeout_ms: c_int) bool {
    var fds = [1]PollFd{.{ .fd = fd, .events = POLLIN }};
    return poll(&fds, 1, timeout_ms) > 0;
}

/// Read a small file in one go.
pub fn readFile(path: [*:0]const u8, buf: []u8) ?[]u8 {
    const fd = open(path, O_RDONLY);
    if (fd < 0) return null;
    defer _ = close(fd);
    const n = read(fd, buf.ptr, buf.len);
    return if (n < 0) null else buf[0..@intCast(n)];
}

/// Prints a line only when it differs from the previous one.
pub const Line = struct {
    last: [512]u8 = undefined,
    len: ?usize = null,

    pub fn emit(self: *Line, text: []const u8) void {
        const n = @min(text.len, self.last.len - 1);
        if (self.len) |len| {
            if (std.mem.eql(u8, self.last[0..len], text[0..n])) return;
        }
        @memcpy(self.last[0..n], text[0..n]);
        self.len = n;
        self.last[n] = '\n';
        _ = write(1, &self.last, n + 1);
    }
};
pub extern fn getrandom(buf: [*]u8, len: usize, flags: c_uint) isize;
