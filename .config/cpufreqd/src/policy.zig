//! Decisions only, no I/O: the config file and when turbo should be on.
const std = @import("std");

pub const Turbo = enum { auto, always, never };

/// Settings for one power source. Null means "leave it alone".
pub const Profile = struct {
    governor: ?[]const u8 = null,
    epp: ?[]const u8 = null,
    epb: ?u8 = null,
    turbo: Turbo = .auto,
};

pub const Config = struct { charger: Profile = .{}, battery: Profile = .{} };

fn bias(value: []const u8) !u8 {
    const names = [_]struct { []const u8, u8 }{
        .{ "performance", 0 },   .{ "balance_performance", 4 }, .{ "default", 6 },
        .{ "balance_power", 8 }, .{ "power", 15 },
    };
    for (names) |entry| {
        if (std.mem.eql(u8, value, entry[0])) return entry[1];
    }
    const number = try std.fmt.parseInt(u8, value, 10);
    return if (number <= 15) number else error.BadBias;
}

/// Reads auto-cpufreq's format. Returned strings point into `text`.
/// Unknown keys are errors so that nothing is silently ignored.
pub fn parse(text: []const u8) !Config {
    var config: Config = .{};
    var profile: ?*Profile = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (std.mem.eql(u8, line, "[charger]")) {
            profile = &config.charger;
        } else if (std.mem.eql(u8, line, "[battery]")) {
            profile = &config.battery;
        } else {
            const section = profile orelse return error.OutsideSection;
            const equals = std.mem.findScalar(u8, line, '=') orelse return error.BadLine;
            const key = std.mem.trim(u8, line[0..equals], " \t");
            const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
            if (std.mem.eql(u8, key, "governor")) {
                section.governor = value;
            } else if (std.mem.eql(u8, key, "energy_performance_preference")) {
                section.epp = value;
            } else if (std.mem.eql(u8, key, "energy_perf_bias")) {
                section.epb = try bias(value);
            } else if (std.mem.eql(u8, key, "turbo")) {
                section.turbo = std.meta.stringToEnum(Turbo, value) orelse return error.BadTurbo;
            } else return error.UnknownKey;
        }
    }
    return config;
}

/// Jiffy counters for one line of /proc/stat.
pub const Times = struct {
    busy: u64 = 0,
    total: u64 = 0,

    /// `fields` follows the "cpuN" label: user nice system idle iowait irq
    /// softirq steal. Guest time is already counted in user.
    pub fn parse(fields: []const u8) Times {
        var times: Times = .{};
        var parts = std.mem.tokenizeScalar(u8, fields, ' ');
        var i: usize = 0;
        while (parts.next()) |part| : (i += 1) {
            if (i == 8) break;
            const value = std.fmt.parseInt(u64, part, 10) catch 0;
            times.total += value;
            if (i != 3 and i != 4) times.busy += value;
        }
        return times;
    }

    /// Percentage busy since `before`.
    pub fn usage(now: Times, before: Times) f32 {
        const total = now.total -| before.total;
        if (total == 0) return 0;
        const busy = now.busy -| before.busy;
        return @as(f32, @floatFromInt(busy)) * 100 / @as(f32, @floatFromInt(total));
    }
};

pub const Load = struct {
    usage: f32 = 0, // all CPUs together, percent
    cpus: usize = 1,
    temperature: f32 = 0, // mean core temperature, °C

    /// How many CPUs' worth of time was busy, wherever it ran.
    pub fn busyCpus(load: Load) f32 {
        return load.usage / 100 * @as(f32, @floatFromInt(load.cpus));
    }
};

/// How long turbo stays on after demand ends, so it does not flicker.
pub const hold_ms = 10_000;

/// The same rule on mains and battery: boost for general load, or for about
/// one thread's worth of work unless the CPU is already hot. Per-CPU figures
/// would miss that thread: the scheduler moves it between CPUs.
pub const Booster = struct {
    last_demand_ms: ?u64 = null,

    pub fn update(self: *Booster, mode: Turbo, load: Load, now_ms: u64) bool {
        switch (mode) {
            .always => return true,
            .never => return false,
            .auto => {},
        }
        if (load.usage >= 20 or (load.busyCpus() >= 0.75 and load.temperature < 70)) {
            self.last_demand_ms = now_ms;
            return true;
        }
        const last = self.last_demand_ms orelse return false;
        return now_ms -| last < hold_ms;
    }
};

test "parses the existing config" {
    const config = try parse(
        \\# comment
        \\[charger]
        \\governor = powersave
        \\energy_performance_preference = balance_performance
        \\energy_perf_bias = balance_performance
        \\turbo = auto
        \\
        \\[battery]
        \\energy_perf_bias = 8
        \\turbo = never
    );
    try std.testing.expectEqualStrings("powersave", config.charger.governor.?);
    try std.testing.expectEqualStrings("balance_performance", config.charger.epp.?);
    try std.testing.expectEqual(4, config.charger.epb.?);
    try std.testing.expectEqual(8, config.battery.epb.?);
    try std.testing.expectEqual(Turbo.never, config.battery.turbo);
    try std.testing.expect(config.battery.governor == null);
}

test "rejects mistakes" {
    try std.testing.expectError(error.UnknownKey, parse("[battery]\ngovenor = x"));
    try std.testing.expectError(error.OutsideSection, parse("turbo = auto"));
    try std.testing.expectError(error.BadTurbo, parse("[battery]\nturbo = sometimes"));
}

test "cpu usage from counters" {
    const before = Times.parse("100 0 100 800 0 0 0 0 0 0");
    const after = Times.parse("150 0 150 850 50 0 0 0 0 0");
    try std.testing.expectEqual(50, after.usage(before));
}

fn once(load: Load) bool {
    var booster: Booster = .{};
    return booster.update(.auto, load, 0);
}

test "turbo demand" {
    // 12 CPUs: 6.25% is three quarters of one.
    try std.testing.expect(!once(.{ .usage = 6, .cpus = 12 }));
    try std.testing.expect(once(.{ .usage = 6.25, .cpus = 12, .temperature = 69 }));
    try std.testing.expect(!once(.{ .usage = 9, .cpus = 12, .temperature = 70 }));
    try std.testing.expect(once(.{ .usage = 20, .cpus = 12, .temperature = 95 }));
}

test "turbo is held briefly, and config overrides it" {
    var booster: Booster = .{};
    try std.testing.expect(booster.update(.auto, .{ .usage = 50 }, 1_000));
    try std.testing.expect(booster.update(.auto, .{}, 1_000 + hold_ms - 1));
    try std.testing.expect(!booster.update(.auto, .{}, 1_000 + hold_ms));
    try std.testing.expect(booster.update(.always, .{}, 0));
    try std.testing.expect(!booster.update(.never, .{ .usage = 100 }, 0));
}
