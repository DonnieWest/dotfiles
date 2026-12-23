//! Long-running i3status-rs blocks: each mode prints one line per change.
const std = @import("std");
const c = @import("c.zig");
const nape = @import("nape.zig");
const kanata = @import("kanata.zig");
const bluetooth = @import("bluetooth.zig");

pub export fn main(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    // Do not outlive the bar, even while blocked with nothing to print.
    _ = c.prctl(c.PR_SET_PDEATHSIG, c.SIGTERM);

    const mode = if (argc == 2) std.mem.span(argv[1]) else "";
    if (std.mem.eql(u8, mode, "nape")) return nape.run();
    if (std.mem.eql(u8, mode, "kanata")) return kanata.run();
    if (std.mem.eql(u8, mode, "bluetooth")) return bluetooth.run();

    const usage = "usage: barhelper nape|kanata|bluetooth\n";
    _ = c.write(2, usage, usage.len);
    return 2;
}
