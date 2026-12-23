//! cpufreqd: keeps the CPU governor, energy preferences and turbo matched to
//! the power source and load. Writes only what differs, and logs each change.
const std = @import("std");
const policy = @import("policy.zig");

extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn close(fd: c_int) c_int;
extern fn read(fd: c_int, buf: [*]u8, len: usize) isize;
extern fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
extern fn access(path: [*:0]const u8, mode: c_int) c_int;
extern fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern fn bind(fd: c_int, addr: *const NetlinkAddress, len: u32) c_int;
extern fn poll(fds: [*]PollFd, n: c_ulong, timeout_ms: c_int) c_int;

extern fn clock_gettime(clock: c_int, out: *Timespec) c_int;
extern fn sigemptyset(set: *SignalSet) c_int;
extern fn sigaddset(set: *SignalSet, signal: c_int) c_int;
extern fn sigprocmask(how: c_int, set: *const SignalSet, old: ?*SignalSet) c_int;
extern fn signalfd(fd: c_int, set: *const SignalSet, flags: c_int) c_int;

const SignalSet = extern struct { bits: [16]u64 };
const Timespec = extern struct { sec: i64, nsec: i64 };
const PollFd = extern struct { fd: c_int, events: c_short, revents: c_short = 0 };
const NetlinkAddress = extern struct { family: u16 = 16, pad: u16 = 0, pid: u32 = 0, groups: u32 };
const interval_ms = 2000;

var sysfs: []const u8 = "/sys";
var procfs: []const u8 = "/proc";
var dry_run = false;

fn say(comptime format: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, format ++ "\n", args) catch return;
    _ = write(1, text.ptr, text.len);
}

fn path(buf: []u8, comptime format: []const u8, args: anytype) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, format, args, 0);
}

fn readFile(name: [:0]const u8, buf: []u8) ?[]const u8 {
    const fd = open(name, 0);
    if (fd < 0) return null;
    defer _ = close(fd);
    var used: usize = 0;
    while (used < buf.len) {
        const n = read(fd, buf[used..].ptr, buf.len - used);
        if (n <= 0) break;
        used += @intCast(n);
    }
    return std.mem.trim(u8, buf[0..used], " \n");
}

/// Write `value` if the file exists and holds something else.
fn set(name: [:0]const u8, value: []const u8) enum { unchanged, changed, failed } {
    var buf: [128]u8 = undefined;
    const current = readFile(name, &buf) orelse return .unchanged;
    if (std.mem.eql(u8, current, value)) return .unchanged;
    if (dry_run) return .changed;
    const fd = open(name, 0o1001); // write-only, truncate
    if (fd < 0) return .failed;
    defer _ = close(fd);
    return if (write(fd, value.ptr, value.len) == value.len) .changed else .failed;
}

/// Without a mains supply (a desktop) the machine counts as charging.
fn charging() bool {
    var name: [256]u8 = undefined;
    var buf: [32]u8 = undefined;
    var mains = false;
    // There is no fixed naming, so try the usual ones for a mains adapter.
    for ([_][]const u8{ "AC", "AC0", "ACAD", "ADP0", "ADP1" }) |supply| {
        const kind = path(&name, "{s}/class/power_supply/{s}/type", .{ sysfs, supply }) catch continue;
        if (!std.mem.eql(u8, readFile(kind, &buf) orelse continue, "Mains")) continue;
        mains = true;
        const online = path(&name, "{s}/class/power_supply/{s}/online", .{ sysfs, supply }) catch continue;
        if (std.mem.eql(u8, readFile(online, &buf) orelse continue, "1")) return true;
    }
    return !mains;
}

/// Apply `profile` to every logical CPU.
fn apply(profile: policy.Profile) void {
    var name: [256]u8 = undefined;
    var buf: [64]u8 = undefined;
    var changed: [3]usize = @splat(0);
    var failed: usize = 0;
    var cpus: usize = 0;

    const status = path(&name, "{s}/devices/system/cpu/intel_pstate/status", .{sysfs}) catch return;
    const pstate_active = std.mem.eql(u8, readFile(status, &buf) orelse "", "active");

    var number: [8]u8 = undefined;
    const epb: ?[]const u8 = if (profile.epb) |v| std.fmt.bufPrint(&number, "{d}", .{v}) catch null else null;

    while (cpus < 1024) : (cpus += 1) {
        const cpu = path(&name, "{s}/devices/system/cpu/cpu{d}", .{ sysfs, cpus }) catch break;
        if (access(cpu, 0) != 0) break;

        // The governor first: it restricts which preferences are accepted.
        // intel_pstate's performance governor fixes the preference itself.
        const settings = [_]struct { file: []const u8, value: ?[]const u8 }{
            .{ .file = "cpufreq/scaling_governor", .value = profile.governor },
            .{ .file = "cpufreq/energy_performance_preference", .value = if (pstate_active and
                std.mem.eql(u8, profile.governor orelse "", "performance")) null else profile.epp },
            .{ .file = "power/energy_perf_bias", .value = epb },
        };
        for (settings, &changed) |setting, *count| {
            const value = setting.value orelse continue;
            const file = path(&name, "{s}/devices/system/cpu/cpu{d}/{s}", .{ sysfs, cpus, setting.file }) catch continue;
            switch (set(file, value)) {
                .changed => count.* += 1,
                .failed => failed += 1,
                .unchanged => {},
            }
        }
    }

    if (changed[0] > 0) say("governor -> {s} on {d} CPUs", .{ profile.governor.?, changed[0] });
    if (changed[1] > 0) say("energy preference -> {s} on {d} CPUs", .{ profile.epp.?, changed[1] });
    if (changed[2] > 0) say("energy bias -> {d} on {d} CPUs", .{ profile.epb.?, changed[2] });
    // Say so once, not every two seconds.
    const S = struct {
        var complained = false;
    };
    if (failed > 0 and !S.complained) {
        say("could not write {d} CPU settings", .{failed});
        S.complained = true;
    }
}

fn setTurbo(on: bool) void {
    var name: [256]u8 = undefined;
    // intel_pstate inverts the sense; other drivers use cpufreq/boost.
    const pstate = path(&name, "{s}/devices/system/cpu/intel_pstate/no_turbo", .{sysfs}) catch return;
    const result = if (access(pstate, 0) == 0)
        set(pstate, if (on) "0" else "1")
    else
        set(path(&name, "{s}/devices/system/cpu/cpufreq/boost", .{sysfs}) catch return, if (on) "1" else "0");
    if (result == .changed) say("turbo {s}", .{if (on) "on" else "off"});
}

/// Mean of the per-core sensors of the coretemp driver, or 0 if there is none.
fn temperature() f32 {
    var name: [256]u8 = undefined;
    var buf: [64]u8 = undefined;
    for (0..64) |hwmon| {
        const driver = path(&name, "{s}/class/hwmon/hwmon{d}/name", .{ sysfs, hwmon }) catch continue;
        if (!std.mem.eql(u8, readFile(driver, &buf) orelse continue, "coretemp")) continue;
        var sum: f32 = 0;
        var cores: f32 = 0;
        // Sensor numbers have gaps.
        for (1..256) |sensor| {
            const label = path(&name, "{s}/class/hwmon/hwmon{d}/temp{d}_label", .{ sysfs, hwmon, sensor }) catch continue;
            if (!std.mem.startsWith(u8, readFile(label, &buf) orelse continue, "Core")) continue;
            const input = path(&name, "{s}/class/hwmon/hwmon{d}/temp{d}_input", .{ sysfs, hwmon, sensor }) catch continue;
            const millis = std.fmt.parseInt(i64, readFile(input, &buf) orelse continue, 10) catch continue;
            sum += @as(f32, @floatFromInt(millis)) / 1000;
            cores += 1;
        }
        return if (cores > 0) sum / cores else 0;
    }
    return 0;
}

/// CPU usage between successive samples.
const Sampler = struct {
    before: policy.Times = .{},

    fn sample(self: *Sampler, load: *policy.Load) void {
        var name: [256]u8 = undefined;
        var buf: [64 * 1024]u8 = undefined;
        const stat = readFile(path(&name, "{s}/stat", .{procfs}) catch return, &buf) orelse return;
        var lines = std.mem.splitScalar(u8, stat, '\n');
        var cpus: usize = 0;
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "cpu")) break;
            const space = std.mem.findScalar(u8, line, ' ') orelse continue;
            if (space == 3) {
                // The "cpu" line is the sum of all the others.
                const now = policy.Times.parse(line[space..]);
                load.usage = now.usage(self.before);
                self.before = now;
            } else cpus += 1;
        }
        load.cpus = @max(cpus, 1);
    }
};

fn nowMs() u64 {
    var t: Timespec = undefined;
    _ = clock_gettime(1, &t); // CLOCK_MONOTONIC
    return @intCast(t.sec * 1000 + @divTrunc(t.nsec, 1_000_000));
}

/// A descriptor that becomes readable on SIGTERM or SIGINT.
fn stopSignals() c_int {
    var mask: SignalSet = undefined;
    _ = sigemptyset(&mask);
    _ = sigaddset(&mask, 15);
    _ = sigaddset(&mask, 2);
    _ = sigprocmask(0, &mask, null); // SIG_BLOCK
    return signalfd(-1, &mask, 0o2000000); // close-on-exec
}

/// Sleep for the interval, returning early if a power supply changes.
/// Returns false when asked to stop.
fn wait(events: c_int, stop: c_int) bool {
    var fds = [2]PollFd{ .{ .fd = stop, .events = 1 }, .{ .fd = events, .events = 1 } };
    var buf: [8192]u8 = undefined;
    // A fixed deadline: unrelated device events must not postpone the checks.
    const deadline = nowMs() + interval_ms;
    while (true) {
        const left = deadline -| nowMs();
        if (left == 0 or poll(&fds, 2, @intCast(left)) <= 0) return true;
        if (fds[0].revents != 0) return false;
        const n = read(events, &buf, buf.len);
        if (n <= 0) return true;
        if (std.mem.find(u8, buf[0..@intCast(n)], "SUBSYSTEM=power_supply") != null) return true;
    }
}

const usage = "usage: cpufreqd [--config FILE] [--once] [--dry-run] [--sysfs DIR] [--procfs DIR]";

pub export fn main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    var config_path: [*:0]const u8 = "/etc/cpufreqd.conf";
    var once = false;
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        const argument = std.mem.span(argv[i]);
        const has_value = i + 1 < argc;
        if (std.mem.eql(u8, argument, "--once")) {
            once = true;
        } else if (std.mem.eql(u8, argument, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, argument, "--config") and has_value) {
            i += 1;
            config_path = argv[i];
        } else if (std.mem.eql(u8, argument, "--sysfs") and has_value) {
            i += 1;
            sysfs = std.mem.span(argv[i]);
        } else if (std.mem.eql(u8, argument, "--procfs") and has_value) {
            i += 1;
            procfs = std.mem.span(argv[i]);
        } else {
            say("{s}", .{usage});
            return 2;
        }
    }

    // Static: the config's strings point into it.
    const S = struct {
        var text: [4096]u8 = undefined;
        var sampler: Sampler = .{};
    };
    const text = readFile(std.mem.span(config_path), &S.text) orelse {
        say("cannot read {s}", .{config_path});
        return 1;
    };
    const config = policy.parse(text) catch |err| {
        say("bad config {s}: {s}", .{ config_path, @errorName(err) });
        return 1;
    };

    const events = socket(16, 2 | 0o2000000, 15); // netlink uevents, datagram, close-on-exec
    const address: NetlinkAddress = .{ .groups = 1 };
    if (events < 0 or bind(events, &address, @sizeOf(NetlinkAddress)) != 0) {
        say("cannot watch power events, polling only", .{});
    }

    const stop = stopSignals();
    var booster: policy.Booster = .{};

    // A first sample, so the first decision is not based on usage since boot.
    var load: policy.Load = .{};
    S.sampler.sample(&load);
    _ = poll(undefined, 0, 500);

    var source: ?bool = null;
    while (true) {
        const on_mains = charging();
        if (source != on_mains) say("on {s}", .{if (on_mains) "mains" else "battery"});
        source = on_mains;

        const profile = if (on_mains) config.charger else config.battery;
        apply(profile);
        S.sampler.sample(&load);
        load.temperature = temperature();
        setTurbo(booster.update(profile.turbo, load, nowMs()));

        if (once) return 0;
        if (!wait(events, stop)) break;
    }
    // Do not leave the CPU capped once nothing is managing it.
    setTurbo(true);
    return 0;
}
