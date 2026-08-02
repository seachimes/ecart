const std = @import("std");

/// The resampler is designed for this group delay and the dry path is delayed to
/// match, so this is the latency the plugin reports to the host.
pub const latency_samples = 32;

/// Both curves are bounded saturators, so their spectrum folds into a bounded
/// number of harmonics and 16x puts the aliasing under the gate.
pub const oversample_factor = 16;

pub const Mode = enum { soft, hard };

pub fn modeFromIndex(index: u8) Mode {
    return switch (index) {
        0 => .soft,
        else => .hard,
    };
}

pub fn shape(comptime mode: Mode, x: f64) f64 {
    return switch (mode) {
        .soft => std.math.tanh(x),
        .hard => std.math.clamp(x, -1, 1),
    };
}

pub const StereoResult = struct {
    mid: f64,
    side: f64,
};

/// `mid` is the average of the two biased branches and `side` their difference
/// with the static offset removed. `bias_shaped` is `shape(mode, bias)`, hoisted
/// because it only changes once per input sample.
fn pairedShape(comptime mode: Mode, driven: f64, bias: f64, bias_shaped: f64) StereoResult {
    if (mode == .soft) {
        // The addition formula for tanh collapses both branches into one call.
        const shaped = std.math.tanh(driven);
        const bias_scale = 1.0 - bias_shaped * bias_shaped;
        const common = bias_scale / (1.0 - shaped * shaped * bias_shaped * bias_shaped);
        return .{ .mid = shaped * common, .side = -bias_shaped * shaped * shaped * common };
    }
    const positive = shape(mode, driven + bias);
    const negative = shape(mode, driven - bias);
    return .{
        .mid = 0.5 * (positive + negative),
        .side = 0.5 * (positive - negative) - bias_shaped,
    };
}

pub const tap_count = latency_samples * oversample_factor + 1;
const input_history = (tap_count + oversample_factor - 1) / oversample_factor;

pub const taps = designTaps();

fn designTaps() [tap_count]f64 {
    @setEvalBranchQuota(200_000);
    const a0 = 0.35875;
    const a1 = 0.48829;
    const a2 = 0.14128;
    const a3 = 0.01168;
    const cutoff = 1.0 / (2.0 * @as(f64, oversample_factor));
    const center = (tap_count - 1) / 2;
    var result: [tap_count]f64 = undefined;
    var sum: f64 = 0;
    for (0..tap_count) |i| {
        const position: f64 = @floatFromInt(@as(isize, @intCast(i)) - @as(isize, center));
        const ideal = if (position == 0)
            2.0 * cutoff
        else
            @sin(2.0 * std.math.pi * cutoff * position) / (std.math.pi * position);
        const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) /
            @as(f64, @floatFromInt(tap_count - 1));
        const window = a0 - a1 * @cos(phase) + a2 * @cos(2.0 * phase) - a3 * @cos(3.0 * phase);
        result[i] = ideal * window;
        sum += result[i];
    }
    for (&result) |*tap| tap.* /= sum;
    return result;
}

pub fn linearChainResponseDb(frequency_hz: f64, sample_rate: f64) f64 {
    const normalized = frequency_hz / (sample_rate * @as(f64, oversample_factor));
    var real: f64 = 0;
    var imaginary: f64 = 0;
    for (taps, 0..) |tap, i| {
        const phase = -2.0 * std.math.pi * normalized * @as(f64, @floatFromInt(i));
        real += tap * @cos(phase);
        imaginary += tap * @sin(phase);
    }
    const magnitude = @sqrt(real * real + imaginary * imaginary);
    return 40.0 * std.math.log10(@max(magnitude, 1e-30));
}

const lanes = 8;
const Lane = @Vector(lanes, f64);

/// A sequential `sum += a * b` is one dependency chain as long as the filter,
/// because floating-point addition may not be reassociated. Accumulating into
/// lanes shortens that chain by `lanes` and widens the multiplies.
fn dot(a: []const f64, b: []const f64) f64 {
    std.debug.assert(a.len == b.len);
    var wide: Lane = @splat(0);
    var index: usize = 0;
    while (index + lanes <= a.len) : (index += lanes) {
        const left: Lane = a[index..][0..lanes].*;
        const right: Lane = b[index..][0..lanes].*;
        wide += left * right;
    }
    var sum = @reduce(.Add, wide);
    while (index < a.len) : (index += 1) sum += a[index] * b[index];
    return sum;
}

pub const Interpolator = struct {
    history: [input_history]f64 = @splat(0),
    write_pos: usize = 0,

    pub fn reset(self: *Interpolator) void {
        self.history = @splat(0);
        self.write_pos = 0;
    }

    pub fn process(self: *Interpolator, input: f64) [oversample_factor]f64 {
        self.write_pos = if (self.write_pos == 0) input_history - 1 else self.write_pos - 1;
        self.history[self.write_pos] = input;
        var output: [oversample_factor]f64 = undefined;
        for (0..oversample_factor) |phase| {
            var sum: f64 = 0;
            var tap_index = phase;
            var index = self.write_pos;
            while (tap_index < tap_count) : (tap_index += oversample_factor) {
                sum += taps[tap_index] * self.history[index];
                index += 1;
                if (index == input_history) index = 0;
            }
            output[phase] = sum * @as(f64, oversample_factor);
        }
        return output;
    }
};

pub const Decimator = struct {
    history: [tap_count]f64 = @splat(0),
    write_pos: usize = 0,

    pub fn reset(self: *Decimator) void {
        self.history = @splat(0);
        self.write_pos = 0;
    }

    pub fn push(self: *Decimator, input: f64, emit: bool) ?f64 {
        self.write_pos = if (self.write_pos == 0) tap_count - 1 else self.write_pos - 1;
        self.history[self.write_pos] = input;
        if (!emit) return null;
        const first_count = tap_count - self.write_pos;
        return dot(taps[0..first_count], self.history[self.write_pos..]) +
            dot(taps[first_count..], self.history[0..self.write_pos]);
    }
};

pub const Shaper = struct {
    interpolator: Interpolator = .{},
    mid_decimator: Decimator = .{},
    side_decimator: Decimator = .{},

    pub fn reset(self: *Shaper) void {
        self.interpolator.reset();
        self.mid_decimator.reset();
        self.side_decimator.reset();
    }

    pub fn process(self: *Shaper, comptime mode: Mode, input: f64, drive: f64, bias: f64) StereoResult {
        const high_rate = self.interpolator.process(input);
        const bias_shaped = shape(mode, bias);
        var result: StereoResult = undefined;
        for (high_rate, 0..) |sample, phase| {
            const shaped = pairedShape(mode, drive * sample, bias, bias_shaped);
            if (self.mid_decimator.push(shaped.mid, phase == 0)) |value| result.mid = value;
            if (self.side_decimator.push(shaped.side, phase == 0)) |value| result.side = value;
        }
        return result;
    }

    /// Crossfades the two curves. Both modes share this resampler, and the
    /// decimator is linear, so mixing before it is exact and neither filter has
    /// to be restarted for a change that only affects the shaping. Kept separate
    /// from `process` so the settled path stays a single-curve loop with nothing
    /// to blend against.
    pub fn blend(
        self: *Shaper,
        comptime from: Mode,
        comptime to: Mode,
        input: f64,
        drive: f64,
        bias: f64,
        amount: f64,
    ) StereoResult {
        const high_rate = self.interpolator.process(input);
        const from_bias = shape(from, bias);
        const to_bias = shape(to, bias);
        var result: StereoResult = undefined;
        for (high_rate, 0..) |sample, phase| {
            const driven = drive * sample;
            const first = pairedShape(from, driven, bias, from_bias);
            const second = pairedShape(to, driven, bias, to_bias);
            const mid = first.mid + amount * (second.mid - first.mid);
            const side = first.side + amount * (second.side - first.side);
            if (self.mid_decimator.push(mid, phase == 0)) |value| result.mid = value;
            if (self.side_decimator.push(side, phase == 0)) |value| result.side = value;
        }
        return result;
    }
};

test "the filter is symmetric and normalized" {
    var sum: f64 = 0;
    for (taps, 0..) |tap, i| {
        sum += tap;
        try std.testing.expectApproxEqAbs(tap, taps[taps.len - 1 - i], 1e-15);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1), sum, 1e-14);
}

test "the filter meets audio-band and image-rejection gates" {
    try std.testing.expect(linearChainResponseDb(20_000, 48_000) > -1);
    try std.testing.expect(linearChainResponseDb(28_000, 48_000) < -70);
}

test "every mode maps zero to exact zero" {
    inline for ([_]Mode{ .soft, .hard }) |mode| {
        try std.testing.expectEqual(@as(f64, 0), shape(mode, 0));
    }
}

test "every mode has an exact silence equilibrium" {
    inline for ([_]Mode{ .soft, .hard }) |mode| {
        var shaper: Shaper = .{};
        for (0..4096) |_| {
            const output = shaper.process(mode, 0, 4, 0.4);
            try std.testing.expectEqual(@as(f64, 0), output.mid);
            try std.testing.expectEqual(@as(f64, 0), output.side);
        }
    }
}

test "paired identity matches direct evaluation" {
    inline for ([_]Mode{ .soft, .hard }) |mode| {
        for ([_]f64{ -24, -3, -0.1, 0, 0.1, 3, 24 }) |driven| {
            for ([_]f64{ 0, 0.2, 0.4, 0.75 }) |bias| {
                const result = pairedShape(mode, driven, bias, shape(mode, bias));
                const positive = shape(mode, driven + bias);
                const negative = shape(mode, driven - bias);
                try std.testing.expectApproxEqAbs(0.5 * (positive + negative), result.mid, 2e-15);
                try std.testing.expectApproxEqAbs(
                    0.5 * (positive - negative) - shape(mode, bias),
                    result.side,
                    2e-15,
                );
            }
        }
    }
}

test "a settled blend equals the plain curve" {
    inline for ([_]Mode{ .soft, .hard }) |mode| {
        var plain: Shaper = .{};
        var blended: Shaper = .{};
        for (0..512) |i| {
            const input = 0.7 * @sin(2.0 * std.math.pi * 997.0 * @as(f64, @floatFromInt(i)) / 48_000.0);
            const a = plain.process(mode, input, 4, 0.4);
            // Fully advanced towards `mode`, so the other curve must not leak.
            const b = blended.blend(if (mode == .soft) .hard else .soft, mode, input, 4, 0.4, 1);
            try std.testing.expectEqual(a.mid, b.mid);
            try std.testing.expectEqual(a.side, b.side);
        }
    }
}

test "the resampler reports the designed latency" {
    var interpolator: Interpolator = .{};
    var decimator: Decimator = .{};
    var peak: f64 = 0;
    var peak_index: usize = 0;
    for (0..96) |i| {
        const high_rate = interpolator.process(if (i == 0) 1 else 0);
        var output: f64 = 0;
        for (high_rate, 0..) |sample, phase| {
            if (decimator.push(sample, phase == 0)) |value| output = value;
        }
        if (@abs(output) > peak) {
            peak = @abs(output);
            peak_index = i;
        }
    }
    try std.testing.expectEqual(latency_samples, peak_index);
}
