//! Lock screen glitch: captures each output and writes an obfuscated
//! `<directory>/<output name>.ppm` for swaylock.
//!
//! The screen is first averaged into large blocks, which is what hides its
//! contents. The glitching on top is only for looks.
const std = @import("std");
const c = @import("c.zig");
const capture = @import("capture.zig");

extern fn alarm(seconds: c_uint) c_uint;

const cell = 32; // block size in pixels: larger hides more
const max_band = 40; // tallest run of rows that shift together
const jitter = 16; // usual sideways shift of a band
const tear = 160; // shift of an occasional torn band
const split = 14; // red/blue separation
const lift = 24; // brightness floor

const Pixel = [3]u8;

/// A captured frame seen the right way up: pixel (x, y) is at
/// `pixels[origin + x * step_x + y * step_y]`.
const View = struct {
    pixels: []const u32,
    format: capture.Format,
    width: usize,
    height: usize,
    origin: isize,
    step_x: isize,
    step_y: isize,

    /// `transform` is a wl_output.transform: quarter turns, plus 4 if flipped.
    fn init(pixels: []const u32, format: capture.Format, width: usize, height: usize, transform: u32) View {
        const w: isize = @intCast(width);
        const h: isize = @intCast(height);
        const turned = transform & 1 != 0;
        var view: View = .{
            .pixels = pixels,
            .format = format,
            .width = if (turned) height else width,
            .height = if (turned) width else height,
            .origin = 0,
            .step_x = 1,
            .step_y = w,
        };
        switch (transform & 3) {
            1 => view.turn((h - 1) * w, -w, 1),
            2 => view.turn(h * w - 1, -1, -w),
            3 => view.turn(w - 1, w, -1),
            else => {},
        }
        if (transform & 4 != 0) {
            view.origin += view.step_x * @as(isize, @intCast(view.width - 1));
            view.step_x = -view.step_x;
        }
        return view;
    }

    fn turn(view: *View, origin: isize, step_x: isize, step_y: isize) void {
        view.origin = origin;
        view.step_x = step_x;
        view.step_y = step_y;
    }

    fn get(view: *const View, x: usize, y: usize) Pixel {
        const at = view.origin + @as(isize, @intCast(x)) * view.step_x + @as(isize, @intCast(y)) * view.step_y;
        const value = view.pixels[@intCast(at)];
        return .{
            @truncate(value >> view.format.red),
            @truncate(value >> view.format.green),
            @truncate(value >> view.format.blue),
        };
    }
};

/// Mean colour of each block.
fn shrink(view: *const View, blocks: []Pixel) void {
    const columns = (view.width + cell - 1) / cell;
    for (blocks, 0..) |*block, i| {
        const left = i % columns * cell;
        const top = i / columns * cell;
        const right = @min(left + cell, view.width);
        const bottom = @min(top + cell, view.height);
        var sum: [3]u32 = @splat(0);
        for (top..bottom) |y| {
            for (left..right) |x| {
                for (&sum, view.get(x, y)) |*total, value| total.* += value;
            }
        }
        const count: u32 = @intCast((right - left) * (bottom - top));
        block.* = .{ @intCast(sum[0] / count), @intCast(sum[1] / count), @intCast(sum[2] / count) };
    }
}

/// Redraws `image` from the blocks: shifted bands and split colour channels,
/// with darker scanlines. Most rows repeat an earlier one and are just copied.
fn render(random: std.Random, image: []Pixel, blocks: []const Pixel, width: usize, height: usize) void {
    const columns = (width + cell - 1) / cell;
    var band_end: usize = 0;
    var shift: isize = 0;
    var apart: isize = 0;
    // The last drawn row of each brightness, while it is still current.
    var drawn: [2]?usize = .{ null, null };

    for (0..height) |y| {
        if (y == band_end) {
            band_end = y + random.intRangeAtMost(usize, 2, max_band);
            const reach: isize = if (random.uintLessThan(u8, 8) == 0) tear else jitter;
            shift = random.intRangeAtMost(isize, -reach, reach);
            apart = random.intRangeAtMost(isize, split / 2, split);
            drawn = .{ null, null };
        }
        if (y % cell == 0) drawn = .{ null, null };

        const row = image[y * width ..][0..width];
        const dark = @intFromBool(y % 4 == 0);
        if (drawn[dark]) |same| {
            @memcpy(row, image[same * width ..][0..width]);
            continue;
        }
        drawn[dark] = y;

        const source = blocks[y / cell * columns ..][0..columns];
        const boost: u8 = if (dark == 1) lift / 2 else lift;
        for (row, 0..) |*pixel, x| {
            const at = @as(isize, @intCast(x)) + shift;
            for (pixel, 0..) |*value, channel| {
                const moved = at + (@as(isize, @intCast(channel)) - 1) * apart;
                const from: usize = @intCast(std.math.clamp(moved, 0, @as(isize, @intCast(width - 1))));
                value.* = source[from / cell][channel] +| boost;
            }
        }
    }
}

fn writeAll(fd: c_int, buf: []const u8) !void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = c.write(fd, buf[done..].ptr, buf.len - done);
        if (n <= 0) return error.WriteFailed;
        done += @intCast(n);
    }
}

fn save(directory: []const u8, name: []const u8, view: *const View, random: std.Random, raw: bool) !void {
    const allocator = std.heap.page_allocator;
    const columns = (view.width + cell - 1) / cell;
    const image = try allocator.alloc(Pixel, view.width * view.height);
    defer allocator.free(image);

    if (raw) {
        for (image, 0..) |*pixel, i| pixel.* = view.get(i % view.width, i / view.width);
    } else {
        const blocks = try allocator.alloc(Pixel, columns * ((view.height + cell - 1) / cell));
        defer allocator.free(blocks);
        shrink(view, blocks);
        render(random, image, blocks, view.width, view.height);
    }

    var path: [512]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&path, "{s}/{s}.ppm", .{ directory, name }, 0);
    const fd = c.open(file, c.O_WRONLY | c.O_CREAT | c.O_EXCL, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var header: [32]u8 = undefined;
    try writeAll(fd, try std.fmt.bufPrint(&header, "P6\n{d} {d}\n255\n", .{ view.width, view.height }));
    try writeAll(fd, std.mem.sliceAsBytes(image));
}

fn process(directory: []const u8, raw: bool) !void {
    var state: capture.State = .{};
    const outputs = try capture.run(&state);

    var seed: u64 = 0;
    _ = c.getrandom(std.mem.asBytes(&seed).ptr, @sizeOf(u64), 0);
    var prng = std.Random.DefaultPrng.init(seed);

    var saved: usize = 0;
    for (outputs) |*output| {
        if (!output.ready) continue;
        const view = View.init(output.pixels, output.format.?, output.width, output.height, output.transform);
        try save(directory, std.mem.sliceTo(&output.name, 0), &view, prng.random(), raw);
        saved += 1;
    }
    if (saved == 0) return error.NothingCaptured;
}

pub export fn main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    // --raw skips the obfuscation, to check capture against grim.
    const raw = argc == 3 and std.mem.eql(u8, std.mem.span(argv[1]), "--raw");
    if (argc != 2 and !raw) {
        const usage = "usage: lockglitch [--raw] <directory>\n";
        _ = c.write(2, usage, usage.len);
        return 2;
    }
    // Never hold up locking: the default SIGALRM action ends the process.
    _ = alarm(2);
    process(std.mem.span(argv[@intCast(argc - 1)]), raw) catch |err| {
        var message: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&message, "lockglitch: {s}\n", .{@errorName(err)}) catch return 1;
        _ = c.write(2, text.ptr, text.len);
        return 1;
    };
    return 0;
}
