//! Battery levels of connected Bluetooth devices, including the second half
//! of split keyboards. Refreshes on BlueZ signals and once a minute.
const std = @import("std");
const c = @import("c.zig");

const Bus = opaque {};
const Message = opaque {};
const Handler = *const fn (*Message, ?*anyopaque, ?*anyopaque) callconv(.c) c_int;

extern fn sd_bus_open_system(bus: *?*Bus) c_int;
extern fn sd_bus_set_method_call_timeout(bus: *Bus, usec: u64) c_int;
extern fn sd_bus_call_method(bus: *Bus, destination: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, member: [*:0]const u8, err: ?*anyopaque, reply: *?*Message, types: [*:0]const u8, ...) c_int;
extern fn sd_bus_add_match(bus: *Bus, slot: ?*anyopaque, match: [*:0]const u8, callback: Handler, userdata: ?*anyopaque) c_int;
extern fn sd_bus_process(bus: *Bus, message: ?*?*Message) c_int;
extern fn sd_bus_wait(bus: *Bus, timeout_usec: u64) c_int;
extern fn sd_bus_message_enter_container(m: *Message, kind: u8, contents: [*:0]const u8) c_int;
extern fn sd_bus_message_exit_container(m: *Message) c_int;
extern fn sd_bus_message_peek_type(m: *Message, kind: *u8, contents: *?[*:0]const u8) c_int;
extern fn sd_bus_message_read_basic(m: *Message, kind: u8, value: *anyopaque) c_int;
extern fn sd_bus_message_read_array(m: *Message, kind: u8, ptr: *?[*]const u8, size: *usize) c_int;
extern fn sd_bus_message_skip(m: *Message, types: ?[*:0]const u8) c_int;
extern fn sd_bus_message_unref(m: *Message) ?*Message;

const Timespec = extern struct { sec: i64, nsec: i64 };
extern fn clock_gettime(clock: c_int, out: *Timespec) c_int;

const user_description = "00002901-0000-1000-8000-00805f9b34fb";

fn Text(comptime size: usize) type {
    return struct {
        buf: [size]u8 = @splat(0),
        len: usize = 0,

        fn set(self: *@This(), value: []const u8) void {
            self.len = @min(value.len, size - 1);
            @memcpy(self.buf[0..self.len], value[0..self.len]);
            self.buf[self.len] = 0;
        }
        fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
        fn z(self: *const @This()) [*:0]const u8 {
            return self.buf[0..self.len :0];
        }
    };
}

const Device = struct { path: Text(128) = .{}, name: Text(128) = .{}, connected: bool = false, battery: ?u8 = null };
const Objects = struct {
    devices: [128]Device = undefined,
    device_count: usize = 0,
    descriptors: [256]Text(128) = undefined,
    descriptor_count: usize = 0,
};

fn readString(m: *Message, kind: u8) ?[]const u8 {
    var value: ?[*:0]const u8 = null;
    if (sd_bus_message_read_basic(m, kind, @ptrCast(&value)) <= 0) return null;
    return std.mem.span(value orelse return null);
}

fn enter(m: *Message, kind: u8, contents: [*:0]const u8) bool {
    return sd_bus_message_enter_container(m, kind, contents) > 0;
}

fn leave(m: *Message) void {
    _ = sd_bus_message_exit_container(m);
}

/// Parse one property (the variant following its name) into `device`.
fn property(m: *Message, interface: []const u8, key: []const u8, device: *Device, is_description: *bool) void {
    var kind: u8 = 0;
    var contents: ?[*:0]const u8 = null;
    if (sd_bus_message_peek_type(m, &kind, &contents) <= 0) return;

    const is_device = std.mem.eql(u8, interface, "org.bluez.Device1");
    if (is_device and std.mem.eql(u8, key, "Connected") and enter(m, 'v', "b")) {
        var value: c_int = 0;
        _ = sd_bus_message_read_basic(m, 'b', &value);
        device.connected = value != 0;
        leave(m);
    } else if (is_device and std.mem.eql(u8, key, "Alias") and enter(m, 'v', "s")) {
        if (readString(m, 's')) |name| device.name.set(name);
        leave(m);
    } else if (std.mem.eql(u8, interface, "org.bluez.Battery1") and std.mem.eql(u8, key, "Percentage") and enter(m, 'v', "y")) {
        var value: u8 = 0;
        _ = sd_bus_message_read_basic(m, 'y', &value);
        device.battery = value;
        leave(m);
    } else if (std.mem.eql(u8, interface, "org.bluez.GattDescriptor1") and std.mem.eql(u8, key, "UUID") and enter(m, 'v', "s")) {
        if (readString(m, 's')) |uuid| is_description.* = std.mem.eql(u8, uuid, user_description);
        leave(m);
    } else {
        _ = sd_bus_message_skip(m, "v");
    }
}

fn parse(m: *Message, out: *Objects) void {
    out.device_count = 0;
    out.descriptor_count = 0;
    if (!enter(m, 'a', "{oa{sa{sv}}}")) return;
    while (enter(m, 'e', "oa{sa{sv}}")) {
        const path = readString(m, 'o') orelse return;
        var device: Device = .{};
        var is_description = false;
        device.path.set(path);

        if (!enter(m, 'a', "{sa{sv}}")) return;
        while (enter(m, 'e', "sa{sv}")) {
            const interface = readString(m, 's') orelse return;
            if (!enter(m, 'a', "{sv}")) {
                // An interface without properties.
                _ = sd_bus_message_skip(m, "a{sv}");
            } else {
                while (enter(m, 'e', "sv")) {
                    const key = readString(m, 's') orelse return;
                    property(m, interface, key, &device, &is_description);
                    leave(m);
                }
                leave(m);
            }
            leave(m);
        }
        leave(m);
        leave(m);

        if (device.connected and device.battery != null and out.device_count < out.devices.len) {
            out.devices[out.device_count] = device;
            out.device_count += 1;
        }
        if (is_description and out.descriptor_count < out.descriptors.len) {
            out.descriptors[out.descriptor_count].set(path);
            out.descriptor_count += 1;
        }
    }
    leave(m);
}

/// GATT ReadValue; the returned bytes are copied into `buf`.
fn readValue(bus: *Bus, path: [*:0]const u8, interface: [*:0]const u8, buf: []u8) ?[]const u8 {
    var reply: ?*Message = null;
    if (sd_bus_call_method(bus, "org.bluez", path, interface, "ReadValue", null, &reply, "a{sv}", @as(c_int, 0)) < 0) return null;
    const m = reply orelse return null;
    defer _ = sd_bus_message_unref(m);
    var ptr: ?[*]const u8 = null;
    var size: usize = 0;
    if (sd_bus_message_read_array(m, 'y', &ptr, &size) < 0) return null;
    const bytes = ptr orelse return null;
    const n = @min(size, buf.len);
    @memcpy(buf[0..n], bytes[0..n]);
    return buf[0..n];
}

/// The split keyboard's other half: a characteristic described "Peripheral".
fn peripheralBattery(bus: *Bus, objects: *const Objects, device: *const Device) ?u8 {
    for (objects.descriptors[0..objects.descriptor_count]) |*descriptor| {
        const path = descriptor.slice();
        const prefix = device.path.slice();
        if (path.len <= prefix.len or !std.mem.startsWith(u8, path, prefix) or path[prefix.len] != '/') continue;

        var buf: [64]u8 = undefined;
        const description = readValue(bus, descriptor.z(), "org.bluez.GattDescriptor1", &buf) orelse continue;
        if (std.mem.find(u8, description, "Peri") == null) continue;

        var characteristic: Text(128) = .{};
        characteristic.set(path[0..std.mem.findScalarLast(u8, path, '/').?]);
        var level: [1]u8 = undefined;
        const value = readValue(bus, characteristic.z(), "org.bluez.GattCharacteristic1", &level) orelse continue;
        if (value.len == 1) return value[0];
    }
    return null;
}

fn append(out: []u8, used: *usize, name: []const u8, battery: u8, peripheral: ?u8) void {
    const separator = if (used.* == 0) " " else " | ";
    const rest = out[used.*..];
    const text = if (peripheral) |right|
        std.fmt.bufPrint(rest, "{s}{s}: L:{d}% R:{d}%", .{ separator, name, battery, right }) catch return
    else
        std.fmt.bufPrint(rest, "{s}{s}: {d}%", .{ separator, name, battery }) catch return;
    used.* += text.len;
}

var scratch: Objects = .{};

fn refresh(bus: *Bus, line: *c.Line) void {
    var reply: ?*Message = null;
    if (sd_bus_call_method(bus, "org.bluez", "/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects", null, &reply, "") < 0) {
        line.emit("");
        return;
    }
    const m = reply orelse return;
    parse(m, &scratch);
    _ = sd_bus_message_unref(m);

    var out: [512]u8 = undefined;
    var used: usize = 0;
    for (scratch.devices[0..scratch.device_count]) |*device| {
        append(&out, &used, device.name.slice(), device.battery.?, peripheralBattery(bus, &scratch, device));
    }
    line.emit(out[0..used]);
}

fn changed(_: *Message, userdata: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    const dirty: *bool = @ptrCast(userdata.?);
    dirty.* = true;
    return 0;
}

fn now() u64 {
    var t: Timespec = undefined;
    _ = clock_gettime(1, &t); // CLOCK_MONOTONIC
    return @intCast(t.sec * 1_000_000 + @divTrunc(t.nsec, 1000));
}

pub fn run() c_int {
    var handle: ?*Bus = null;
    if (sd_bus_open_system(&handle) < 0) return 1;
    const bus = handle.?;
    _ = sd_bus_set_method_call_timeout(bus, 5_000_000);

    // GATT property changes are deliberately not matched: our own reads
    // change them, which would refresh forever.
    var dirty = false;
    const matches = [_][*:0]const u8{
        "type='signal',sender='org.bluez',member='PropertiesChanged',arg0='org.bluez.Device1'",
        "type='signal',sender='org.bluez',member='PropertiesChanged',arg0='org.bluez.Battery1'",
        "type='signal',sender='org.bluez',interface='org.freedesktop.DBus.ObjectManager'",
    };
    for (matches) |match| {
        if (sd_bus_add_match(bus, null, match, changed, &dirty) < 0) return 1;
    }

    var line: c.Line = .{};
    var due = now();
    while (true) {
        const processed = sd_bus_process(bus, null);
        if (processed < 0) return 1;

        // Bring the refresh forward, coalescing bursts such as scan results.
        if (dirty) {
            dirty = false;
            due = @min(due, now() + 2_000_000);
        }
        const time = now();
        if (time >= due) {
            refresh(bus, &line);
            due = now() + 60_000_000;
            continue;
        }
        if (processed > 0) continue;
        if (sd_bus_wait(bus, due - time) < 0) return 1;
    }
}

test "formats single and split devices" {
    var out: [128]u8 = undefined;
    var used: usize = 0;
    append(&out, &used, "Mouse", 80, null);
    append(&out, &used, "Corne", 90, 70);
    try std.testing.expectEqualStrings(" Mouse: 80% | Corne: L:90% R:70%", out[0..used]);
}
