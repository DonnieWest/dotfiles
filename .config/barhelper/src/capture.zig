//! Grabs one frame of every output into shared memory, using
//! ext-image-copy-capture.
const std = @import("std");
const wl = @import("wl");
const c = @import("c.zig");

extern fn memfd_create(name: [*:0]const u8, flags: c_uint) c_int;
extern fn ftruncate(fd: c_int, length: i64) c_int;
extern fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) ?*anyopaque;
extern fn close(fd: c_int) c_int;

/// Where each channel's top eight bits sit in a 32-bit pixel.
pub const Format = struct { red: u5, green: u5, blue: u5 };

fn formatOf(code: u32) ?Format {
    return switch (code) {
        wl.WL_SHM_FORMAT_XRGB8888, wl.WL_SHM_FORMAT_ARGB8888 => .{ .red = 16, .green = 8, .blue = 0 },
        wl.WL_SHM_FORMAT_XBGR8888, wl.WL_SHM_FORMAT_ABGR8888 => .{ .red = 0, .green = 8, .blue = 16 },
        wl.WL_SHM_FORMAT_XRGB2101010, wl.WL_SHM_FORMAT_ARGB2101010 => .{ .red = 22, .green = 12, .blue = 2 },
        wl.WL_SHM_FORMAT_XBGR2101010, wl.WL_SHM_FORMAT_ABGR2101010 => .{ .red = 2, .green = 12, .blue = 22 },
        else => null,
    };
}

pub const Output = struct {
    handle: ?*wl.struct_wl_output = null,
    name: [64]u8 = @splat(0),
    session: ?*wl.struct_ext_image_copy_capture_session_v1 = null,
    width: u32 = 0,
    height: u32 = 0,
    code: u32 = 0,
    format: ?Format = null,
    constrained: bool = false,
    transform: u32 = 0,
    pixels: []const u32 = &.{},
    ready: bool = false,
    failed: bool = false,
};

pub const State = struct {
    shm: ?*wl.struct_wl_shm = null,
    sources: ?*wl.struct_ext_output_image_capture_source_manager_v1 = null,
    copier: ?*wl.struct_ext_image_copy_capture_manager_v1 = null,
    outputs: [8]Output = @splat(.{}),
    count: usize = 0,
};

fn bind(comptime T: type, registry: ?*wl.struct_wl_registry, id: u32, interface: *const wl.struct_wl_interface, version: u32) ?*T {
    return @ptrCast(wl.wl_registry_bind(registry, id, interface, version));
}

fn global(data: ?*anyopaque, registry: ?*wl.struct_wl_registry, id: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
    const state: *State = @ptrCast(@alignCast(data.?));
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(interface)));
    if (std.mem.eql(u8, name, "wl_shm")) {
        state.shm = bind(wl.struct_wl_shm, registry, id, &wl.wl_shm_interface, 1);
    } else if (std.mem.eql(u8, name, "ext_output_image_capture_source_manager_v1")) {
        state.sources = bind(wl.struct_ext_output_image_capture_source_manager_v1, registry, id, &wl.ext_output_image_capture_source_manager_v1_interface, 1);
    } else if (std.mem.eql(u8, name, "ext_image_copy_capture_manager_v1")) {
        state.copier = bind(wl.struct_ext_image_copy_capture_manager_v1, registry, id, &wl.ext_image_copy_capture_manager_v1_interface, 1);
    } else if (std.mem.eql(u8, name, "wl_output") and version >= 4 and state.count < state.outputs.len) {
        const output = &state.outputs[state.count];
        state.count += 1;
        output.handle = bind(wl.struct_wl_output, registry, id, &wl.wl_output_interface, 4);
        _ = wl.wl_output_add_listener(output.handle, &output_listener, output);
    }
}

fn globalRemove(_: ?*anyopaque, _: ?*wl.struct_wl_registry, _: u32) callconv(.c) void {}

const registry_listener: wl.struct_wl_registry_listener = .{ .global = global, .global_remove = globalRemove };

fn outputName(data: ?*anyopaque, _: ?*wl.struct_wl_output, name: [*c]const u8) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    const text = std.mem.span(@as([*:0]const u8, @ptrCast(name)));
    const n = @min(text.len, output.name.len - 1);
    @memcpy(output.name[0..n], text[0..n]);
}

fn geometry(_: ?*anyopaque, _: ?*wl.struct_wl_output, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*c]const u8, _: [*c]const u8, _: i32) callconv(.c) void {}
fn mode(_: ?*anyopaque, _: ?*wl.struct_wl_output, _: u32, _: i32, _: i32, _: i32) callconv(.c) void {}
fn outputDone(_: ?*anyopaque, _: ?*wl.struct_wl_output) callconv(.c) void {}
fn scale(_: ?*anyopaque, _: ?*wl.struct_wl_output, _: i32) callconv(.c) void {}
fn description(_: ?*anyopaque, _: ?*wl.struct_wl_output, _: [*c]const u8) callconv(.c) void {}

const output_listener: wl.struct_wl_output_listener = .{
    .geometry = geometry,
    .mode = mode,
    .done = outputDone,
    .scale = scale,
    .name = outputName,
    .description = description,
};

const Session = ?*wl.struct_ext_image_copy_capture_session_v1;

fn bufferSize(data: ?*anyopaque, _: Session, width: u32, height: u32) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    output.width = width;
    output.height = height;
}

fn shmFormat(data: ?*anyopaque, _: Session, code: u32) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    if (output.format != null) return;
    if (formatOf(code)) |format| {
        output.format = format;
        output.code = code;
    }
}

fn dmabufDevice(_: ?*anyopaque, _: Session, _: [*c]wl.struct_wl_array) callconv(.c) void {}
fn dmabufFormat(_: ?*anyopaque, _: Session, _: u32, _: [*c]wl.struct_wl_array) callconv(.c) void {}

fn constraintsDone(data: ?*anyopaque, _: Session) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    output.constrained = true;
}

fn stopped(data: ?*anyopaque, _: Session) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    output.failed = true;
}

const session_listener: wl.struct_ext_image_copy_capture_session_v1_listener = .{
    .buffer_size = bufferSize,
    .shm_format = shmFormat,
    .dmabuf_device = dmabufDevice,
    .dmabuf_format = dmabufFormat,
    .done = constraintsDone,
    .stopped = stopped,
};

const Frame = ?*wl.struct_ext_image_copy_capture_frame_v1;

fn transform(data: ?*anyopaque, _: Frame, value: u32) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    output.transform = value;
}

fn damage(_: ?*anyopaque, _: Frame, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}
fn presentationTime(_: ?*anyopaque, _: Frame, _: u32, _: u32, _: u32) callconv(.c) void {}

fn ready(data: ?*anyopaque, _: Frame) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    output.ready = true;
}

fn failed(data: ?*anyopaque, _: Frame, _: u32) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    output.failed = true;
}

const frame_listener: wl.struct_ext_image_copy_capture_frame_v1_listener = .{
    .transform = transform,
    .damage = damage,
    .presentation_time = presentationTime,
    .ready = ready,
    .failed = failed,
};

/// Allocate a shared buffer for `output` and ask for a frame.
fn request(state: *State, output: *Output) !void {
    const format_code = output.code;
    const stride = output.width * 4;
    const size = @as(usize, stride) * output.height;
    if (output.format == null or size == 0 or size > std.math.maxInt(i32)) return error.Unsupported;

    const fd = memfd_create("lockglitch", 1); // MFD_CLOEXEC
    if (fd < 0) return error.NoMemory;
    defer _ = close(fd);
    if (ftruncate(fd, @intCast(size)) != 0) return error.NoMemory;
    const map = mmap(null, size, 3, 1, fd, 0) orelse return error.NoMemory; // read|write, shared
    if (@intFromPtr(map) == std.math.maxInt(usize)) return error.NoMemory;
    output.pixels = @as([*]const u32, @ptrCast(@alignCast(map)))[0 .. size / 4];

    const pool = wl.wl_shm_create_pool(state.shm, fd, @intCast(size));
    const buffer = wl.wl_shm_pool_create_buffer(pool, 0, @intCast(output.width), @intCast(output.height), @intCast(stride), format_code);
    wl.wl_shm_pool_destroy(pool);

    const frame = wl.ext_image_copy_capture_session_v1_create_frame(output.session);
    _ = wl.ext_image_copy_capture_frame_v1_add_listener(frame, &frame_listener, output);
    wl.ext_image_copy_capture_frame_v1_attach_buffer(frame, buffer);
    wl.ext_image_copy_capture_frame_v1_damage_buffer(frame, 0, 0, @intCast(output.width), @intCast(output.height));
    wl.ext_image_copy_capture_frame_v1_capture(frame);
}

/// Whether every output has reached `field` or given up.
fn settled(outputs: []const Output, comptime field: []const u8) bool {
    for (outputs) |output| {
        if (!output.failed and !@field(output, field)) return false;
    }
    return true;
}

/// Handles events until every output settles, or sway goes quiet: an output
/// that is powered off may never answer.
fn wait(display: *wl.struct_wl_display, outputs: []const Output, comptime field: []const u8) !void {
    while (!settled(outputs, field)) {
        const pending = wl.wl_display_dispatch_pending(display);
        if (pending < 0) return error.Disconnected;
        if (pending > 0) continue;
        if (wl.wl_display_flush(display) < 0) return error.Disconnected;
        if (!c.readable(wl.wl_display_get_fd(display), 500)) return;
        if (wl.wl_display_dispatch(display) < 0) return error.Disconnected;
    }
}

/// Captures every output it can; check `ready` on each. The connection is left open: the process is
/// short-lived and exit releases everything.
pub fn run(state: *State) ![]const Output {
    const display = wl.wl_display_connect(null) orelse return error.NoDisplay;
    const registry = wl.wl_display_get_registry(display);
    _ = wl.wl_registry_add_listener(registry, &registry_listener, state);
    // Once for the globals, again for the output names.
    if (wl.wl_display_roundtrip(display) < 0 or wl.wl_display_roundtrip(display) < 0) return error.Disconnected;
    if (state.shm == null or state.sources == null or state.copier == null or state.count == 0) return error.Unsupported;

    const outputs = state.outputs[0..state.count];
    for (outputs) |*output| {
        const source = wl.ext_output_image_capture_source_manager_v1_create_source(state.sources, output.handle);
        output.session = wl.ext_image_copy_capture_manager_v1_create_session(state.copier, source, 0);
        _ = wl.ext_image_copy_capture_session_v1_add_listener(output.session, &session_listener, output);
    }
    try wait(display, outputs, "constrained");
    // A powered-off monitor, say, must not cost the others their image.
    for (outputs) |*output| {
        if (output.constrained and !output.failed) request(state, output) catch {
            output.failed = true;
        };
    }
    try wait(display, outputs, "ready");
    return outputs;
}
