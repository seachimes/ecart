const std = @import("std");

pub const param_count: i32 = 7;
pub const id_bypass: u32 = 0;
pub const id_drive: u32 = 1;
pub const id_bias: u32 = 2;
pub const id_width: u32 = 3;
pub const id_mix: u32 = 4;
pub const id_output: u32 = 5;
pub const id_mode: u32 = 6;

pub const drive_min_db: f64 = 0;
pub const drive_max_db: f64 = 30;
pub const bias_max: f64 = 0.75;
pub const width_max: f64 = 2;
pub const output_min_db: f64 = -18;
pub const output_max_db: f64 = 6;

/// Names in host order. The DSP owns the curves; this module only owns the
/// discrete parameter that selects between them.
pub const mode_names = [_][]const u8{ "Soft", "Hard" };
pub const mode_step_count: i32 = mode_names.len - 1;

pub const defaults = [_]f64{
    0,
    0.2,
    0.4,
    0.5,
    1,
    0.625,
    0,
};

pub const ids = [_]u32{
    id_bypass,
    id_drive,
    id_bias,
    id_width,
    id_mix,
    id_output,
    id_mode,
};

pub const Snapshot = struct {
    enabled: bool,
    mode_index: u8,
    drive_db: f64,
    bias: f64,
    width: f64,
    mix: f64,
    output_db: f64,
};

pub fn driveFromNormalized(value: f64) f64 {
    return drive_min_db + normalized(value) * (drive_max_db - drive_min_db);
}

pub fn driveToNormalized(value: f64) f64 {
    return normalized((value - drive_min_db) / (drive_max_db - drive_min_db));
}

pub fn biasFromNormalized(value: f64) f64 {
    return normalized(value) * bias_max;
}

pub fn biasToNormalized(value: f64) f64 {
    return normalized(value / bias_max);
}

pub fn widthFromNormalized(value: f64) f64 {
    return normalized(value) * width_max;
}

pub fn widthToNormalized(value: f64) f64 {
    return normalized(value / width_max);
}

pub fn outputFromNormalized(value: f64) f64 {
    return output_min_db + normalized(value) * (output_max_db - output_min_db);
}

pub fn outputToNormalized(value: f64) f64 {
    return normalized((value - output_min_db) / (output_max_db - output_min_db));
}

/// Hosts hand a stepped parameter back as any point in `[0, 1]`, so the step is
/// recovered by rounding rather than by trusting the exact value.
pub fn modeIndexFromNormalized(value: f64) u8 {
    const steps: f64 = @floatFromInt(mode_step_count);
    return @intFromFloat(@round(normalized(value) * steps));
}

/// A stepped parameter's plain value is its step index.
pub fn modeIndexFromPlain(plain: f64) u8 {
    if (!std.math.isFinite(plain)) return 0;
    const steps: f64 = @floatFromInt(mode_step_count);
    return @intFromFloat(std.math.clamp(@round(plain), 0, steps));
}

pub fn modeIndexToNormalized(index: u8) f64 {
    const steps: f64 = @floatFromInt(mode_step_count);
    return normalized(@as(f64, @floatFromInt(index)) / steps);
}

fn normalized(value: f64) f64 {
    if (!std.math.isFinite(value)) return 0;
    return std.math.clamp(value, 0, 1);
}

pub const ParamState = struct {
    values: [param_count]std.atomic.Value(u64),

    pub fn init() ParamState {
        var values: [param_count]std.atomic.Value(u64) = undefined;
        for (&values, defaults) |*slot, value| {
            slot.* = std.atomic.Value(u64).init(@bitCast(value));
        }
        return .{ .values = values };
    }

    fn index(id: u32) ?usize {
        return switch (id) {
            id_bypass => 0,
            id_drive => 1,
            id_bias => 2,
            id_width => 3,
            id_mix => 4,
            id_output => 5,
            id_mode => 6,
            else => null,
        };
    }

    pub fn setNormalized(self: *ParamState, id: u32, value: f64) bool {
        const i = index(id) orelse return false;
        if (!std.math.isFinite(value)) return false;
        self.values[i].store(@bitCast(std.math.clamp(value, 0, 1)), .monotonic);
        return true;
    }

    pub fn getNormalized(self: *const ParamState, id: u32) f64 {
        const i = index(id) orelse return 0;
        return @bitCast(self.values[i].load(.monotonic));
    }

    pub fn snapshot(self: *const ParamState) Snapshot {
        return .{
            .enabled = self.getNormalized(id_bypass) < 0.5,
            .mode_index = modeIndexFromNormalized(self.getNormalized(id_mode)),
            .drive_db = driveFromNormalized(self.getNormalized(id_drive)),
            .bias = biasFromNormalized(self.getNormalized(id_bias)),
            .width = widthFromNormalized(self.getNormalized(id_width)),
            .mix = self.getNormalized(id_mix),
            .output_db = outputFromNormalized(self.getNormalized(id_output)),
        };
    }
};

test "defaults map to product values" {
    var state = ParamState.init();
    const value = state.snapshot();
    try std.testing.expect(value.enabled);
    try std.testing.expectEqual(@as(f64, 6), value.drive_db);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), value.bias, 1e-15);
    try std.testing.expectEqual(@as(f64, 1), value.width);
    try std.testing.expectEqual(@as(f64, 1), value.mix);
    try std.testing.expectEqual(@as(f64, -3), value.output_db);
    try std.testing.expectEqual(@as(u8, 0), value.mode_index);
}

test "mode rounds to the nearest step and round trips" {
    for (0..mode_names.len) |i| {
        const index: u8 = @intCast(i);
        try std.testing.expectEqual(index, modeIndexFromNormalized(modeIndexToNormalized(index)));
    }
    // Values a host may send between steps, and outside the range entirely.
    try std.testing.expectEqual(@as(u8, 0), modeIndexFromNormalized(0.49));
    try std.testing.expectEqual(@as(u8, 1), modeIndexFromNormalized(0.51));
    try std.testing.expectEqual(@as(u8, 0), modeIndexFromNormalized(std.math.nan(f64)));
    try std.testing.expectEqual(@as(u8, 1), modeIndexFromNormalized(9));
}

test "set rejects invalid values and clamps range" {
    var state = ParamState.init();
    try std.testing.expect(!state.setNormalized(99, 0.5));
    try std.testing.expect(!state.setNormalized(id_drive, std.math.nan(f64)));
    try std.testing.expect(state.setNormalized(id_drive, 2));
    try std.testing.expectEqual(@as(f64, drive_max_db), state.snapshot().drive_db);
}

test "plain mappings round trip" {
    for ([_]f64{ 0, 0.1, 0.5, 0.9, 1 }) |value| {
        try std.testing.expectApproxEqAbs(value, driveToNormalized(driveFromNormalized(value)), 1e-15);
        try std.testing.expectApproxEqAbs(value, biasToNormalized(biasFromNormalized(value)), 1e-15);
        try std.testing.expectApproxEqAbs(value, widthToNormalized(widthFromNormalized(value)), 1e-15);
        try std.testing.expectApproxEqAbs(value, outputToNormalized(outputFromNormalized(value)), 1e-15);
    }
}

test {
    std.testing.refAllDecls(@This());
}
