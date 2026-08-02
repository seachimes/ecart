const std = @import("std");
const filter = @import("filter.zig");
const oversampler = @import("oversampler.zig");

pub const min_sample_rate: f64 = 1_000.0;
pub const max_sample_rate: f64 = 1_536_000.0;
pub const latency_samples: usize = oversampler.latency_samples;
pub const Mode = oversampler.Mode;
const dc_cutoff_hz = 5.0;

/// Soft and hard reach the same output only where the signal is small, so an
/// instant switch steps wherever it is not. Long enough to ride that out, short
/// enough that the switch still feels immediate.
const mode_fade_seconds = 0.020;

pub const Settings = struct {
    enabled: bool,
    mode: Mode,
    drive_db: f64,
    bias: f64,
    width: f64,
    mix: f64,
    output_db: f64,
};

const StereoDelay = struct {
    const Frame = struct { mid: f64, side: f64 };

    mid: [latency_samples + 1]f64 = @splat(0),
    side: [latency_samples + 1]f64 = @splat(0),
    write_pos: usize = 0,

    fn reset(self: *StereoDelay) void {
        self.mid = @splat(0);
        self.side = @splat(0);
        self.write_pos = 0;
    }

    fn process(self: *StereoDelay, mid: f64, side: f64) Frame {
        self.mid[self.write_pos] = mid;
        self.side[self.write_pos] = side;
        const read_pos = (self.write_pos + 1) % self.mid.len;
        const output: Frame = .{ .mid = self.mid[read_pos], .side = self.side[read_pos] };
        self.write_pos = read_pos;
        return output;
    }
};

pub const Engine = struct {
    sample_rate: f64,
    /// Both modes run through this one resampler, so a mode change never
    /// disturbs the filter state.
    shaper: oversampler.Shaper = .{},
    mode: Mode = .soft,
    /// Samples elapsed in the crossfade towards `mode`, which is fading away
    /// from the only other mode. Counting in samples rather than in a fraction
    /// lets `process` split a block at the exact sample the switch settles on.
    fade_position: u32,
    fade_length: u32,
    delay: StereoDelay = .{},
    mid_dc: filter.DcBlocker,
    side_high_pass: filter.FourthOrderHighPass,
    drive: filter.Smoother,
    bias: filter.Smoother,
    width: filter.Smoother,
    mix: filter.Smoother,
    output: filter.Smoother,

    pub fn init(sample_rate: f64) !Engine {
        if (!std.math.isFinite(sample_rate) or
            sample_rate < min_sample_rate or
            sample_rate > max_sample_rate)
        {
            return error.InvalidSampleRate;
        }
        const fade_length: u32 = @intFromFloat(@max(1, @round(mode_fade_seconds * sample_rate)));
        return .{
            .sample_rate = sample_rate,
            .fade_position = fade_length,
            .fade_length = fade_length,
            .mid_dc = try filter.DcBlocker.init(sample_rate, dc_cutoff_hz),
            .side_high_pass = try filter.FourthOrderHighPass.init(sample_rate, 160),
            .drive = filter.Smoother.init(sample_rate, 0.010),
            .bias = filter.Smoother.init(sample_rate, 0.010),
            .width = filter.Smoother.init(sample_rate, 0.010),
            .mix = filter.Smoother.init(sample_rate, 0.005),
            .output = filter.Smoother.init(sample_rate, 0.010),
        };
    }

    pub fn reset(self: *Engine) void {
        self.shaper.reset();
        self.fade_position = self.fade_length;
        self.delay.reset();
        self.mid_dc.reset();
        self.side_high_pass.reset();
        self.drive.reset();
        self.bias.reset();
        self.width.reset();
        self.mix.reset();
        self.output.reset();
    }

    fn switchTo(self: *Engine, target: Mode) void {
        if (target == self.mode) return;
        if (self.fade_position < self.fade_length) {
            // Reversing a fade that is still running, since there are only two
            // modes. Mirroring its position keeps a fast there-and-back switch
            // continuous.
            self.fade_position = self.fade_length - self.fade_position;
        } else {
            self.fade_position = 0;
        }
        self.mode = target;
    }

    fn fadingFrame(self: *Engine, input: f64, drive: f64, bias: f64) oversampler.StereoResult {
        const amount = @as(f64, @floatFromInt(self.fade_position)) /
            @as(f64, @floatFromInt(self.fade_length));
        self.fade_position += 1;
        // Both ends share the resampler, so the blend happens before the
        // decimator, where it is exact.
        return if (self.mode == .hard)
            self.shaper.blend(.soft, .hard, input, drive, bias, amount)
        else
            self.shaper.blend(.hard, .soft, input, drive, bias, amount);
    }

    /// `mode` is null for the stretch of a block that is still crossfading,
    /// which is the one case that has to shape both ends of the switch.
    fn render(
        self: *Engine,
        comptime mode: ?Mode,
        in_l: []const f32,
        in_r: []const f32,
        out_l: []f32,
        out_r: []f32,
    ) void {
        for (in_l, in_r, out_l, out_r) |raw_l, raw_r, *dst_l, *dst_r| {
            const left = sanitize(raw_l);
            const right = sanitize(raw_r);
            const mid = 0.5 * (left + right);
            const side = 0.5 * (left - right);
            const dry = self.delay.process(mid, side);
            const drive = self.drive.next();
            const bias = self.bias.next();
            const shaped = if (mode) |curve|
                self.shaper.process(curve, mid, drive, bias)
            else
                self.fadingFrame(mid, drive, bias);
            const wet_mid = self.mid_dc.process(shaped.mid);
            const generated_side = self.side_high_pass.process(shaped.side);
            const wet = self.mix.next();
            const out_mid = dry.mid + wet * (wet_mid - dry.mid);
            const out_side = dry.side + wet * self.width.next() * generated_side;
            const gain = self.output.next();
            dst_l.* = finiteF32((out_mid + out_side) * gain);
            dst_r.* = finiteF32((out_mid - out_side) * gain);
        }
    }

    pub fn process(
        self: *Engine,
        in_l: []const f32,
        in_r: []const f32,
        out_l: []f32,
        out_r: []f32,
        settings: Settings,
    ) void {
        const count = @min(@min(in_l.len, in_r.len), @min(out_l.len, out_r.len));
        self.switchTo(settings.mode);
        self.drive.setTarget(dbToGain(clampFinite(settings.drive_db, 0, 30, 0)));
        self.bias.setTarget(clampFinite(settings.bias, 0, 0.75, 0));
        self.width.setTarget(clampFinite(settings.width, 0, 2, 1));
        self.mix.setTarget(if (settings.enabled) clampFinite(settings.mix, 0, 1, 0) else 0);
        self.output.setTarget(if (settings.enabled)
            dbToGain(clampFinite(settings.output_db, -18, 6, 0))
        else
            1);

        // The crossfade gets its own segment, so the settled remainder of the
        // block runs a loop with the curve resolved at compile time. Choosing
        // per sample instead costs the steady state around an eighth of its
        // throughput.
        const fading = @min(count, @as(usize, self.fade_length - self.fade_position));
        self.render(null, in_l[0..fading], in_r[0..fading], out_l[0..fading], out_r[0..fading]);
        switch (self.mode) {
            inline else => |mode| self.render(
                mode,
                in_l[fading..count],
                in_r[fading..count],
                out_l[fading..count],
                out_r[fading..count],
            ),
        }
    }
};

pub fn tailSamples(sample_rate: f64) u32 {
    const seconds = @log(2.0 / filter.state_zero_threshold) /
        (2.0 * std.math.pi * dc_cutoff_hz);
    return @intFromFloat(@ceil(sample_rate * seconds + latency_samples));
}

fn sanitize(value: f32) f64 {
    return if (std.math.isFinite(value)) value else 0;
}

fn clampFinite(value: f64, lower: f64, upper: f64, fallback: f64) f64 {
    return if (std.math.isFinite(value)) std.math.clamp(value, lower, upper) else fallback;
}

fn finiteF32(value: f64) f32 {
    if (!std.math.isFinite(value)) return 0;
    return @floatCast(std.math.clamp(value, -@as(f64, std.math.floatMax(f32)), std.math.floatMax(f32)));
}

fn dbToGain(db: f64) f64 {
    return std.math.exp2(db / 6.020599913279624);
}

const test_settings: Settings = .{
    .enabled = true,
    .mode = .soft,
    .drive_db = 12,
    .bias = 0.3,
    .width = 1,
    .mix = 1,
    .output_db = 0,
};

test "init validates sample rate" {
    for ([_]f64{
        0,
        min_sample_rate - 1,
        std.math.nan(f64),
        std.math.inf(f64),
        max_sample_rate + 1,
    }) |rate| {
        try std.testing.expectError(error.InvalidSampleRate, Engine.init(rate));
    }
    _ = try Engine.init(min_sample_rate);
    _ = try Engine.init(max_sample_rate);
}

test "silence remains bit-exact silence" {
    var engine = try Engine.init(48_000);
    var input: [4096]f32 = @splat(0);
    var left: [4096]f32 = undefined;
    var right: [4096]f32 = undefined;
    engine.process(&input, &input, &left, &right, test_settings);
    for (left, right) |l, r| {
        try std.testing.expectEqual(@as(f32, 0), l);
        try std.testing.expectEqual(@as(f32, 0), r);
    }
}

test "mono fold-down cancels generated side" {
    var narrow = try Engine.init(48_000);
    var wide = try Engine.init(48_000);
    var input: [8192]f32 = undefined;
    var narrow_left: [8192]f32 = undefined;
    var narrow_right: [8192]f32 = undefined;
    var wide_left: [8192]f32 = undefined;
    var wide_right: [8192]f32 = undefined;
    for (&input, 0..) |*sample, i| {
        sample.* = @floatCast(0.7 * @sin(2.0 * std.math.pi * 997.0 * @as(f64, @floatFromInt(i)) / 48_000.0));
    }
    var narrow_settings = test_settings;
    narrow_settings.width = 0;
    var wide_settings = test_settings;
    wide_settings.width = 1.5;
    narrow.process(&input, &input, &narrow_left, &narrow_right, narrow_settings);
    wide.process(&input, &input, &wide_left, &wide_right, wide_settings);
    var side_energy: f64 = 0;
    var mid_energy: f64 = 0;
    var error_energy: f64 = 0;
    for (
        narrow_left[2048..],
        narrow_right[2048..],
        wide_left[2048..],
        wide_right[2048..],
    ) |nl, nr, wl, wr| {
        const narrow_sum = @as(f64, nl) + nr;
        const wide_sum = @as(f64, wl) + wr;
        const difference = @as(f64, wl) - wr;
        side_energy += difference * difference;
        mid_energy += narrow_sum * narrow_sum;
        error_energy += (wide_sum - narrow_sum) * (wide_sum - narrow_sum);
    }
    try std.testing.expect(side_energy > mid_energy * 1e-5);
    try std.testing.expect(error_energy < mid_energy * 1e-13);
}

test "bypass is the reported delayed dry signal" {
    var engine = try Engine.init(48_000);
    var input: [256]f32 = @splat(0);
    var left: [256]f32 = undefined;
    var right: [256]f32 = undefined;
    input[0] = 0.5;
    var settings = test_settings;
    settings.enabled = false;
    settings.output_db = 0;
    engine.process(&input, &input, &left, &right, settings);
    try std.testing.expectEqual(@as(f32, 0.5), left[latency_samples]);
    try std.testing.expectEqual(@as(f32, 0.5), right[latency_samples]);
}

test "non-finite input cannot poison state" {
    var engine = try Engine.init(48_000);
    var left_in: [512]f32 = @splat(0.25);
    var right_in: [512]f32 = @splat(-0.25);
    var left_out: [512]f32 = undefined;
    var right_out: [512]f32 = undefined;
    left_in[7] = std.math.nan(f32);
    right_in[11] = std.math.inf(f32);
    engine.process(&left_in, &right_in, &left_out, &right_out, test_settings);
    for (left_out, right_out) |l, r| {
        try std.testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
    }
}

test "non-finite settings cannot poison state" {
    var engine = try Engine.init(48_000);
    var input: [1024]f32 = @splat(0.25);
    var left: [1024]f32 = undefined;
    var right: [1024]f32 = undefined;
    const invalid: Settings = .{
        .enabled = true,
        .mode = .soft,
        .drive_db = std.math.nan(f64),
        .bias = std.math.inf(f64),
        .width = std.math.nan(f64),
        .mix = std.math.inf(f64),
        .output_db = std.math.nan(f64),
    };
    engine.process(&input, &input, &left, &right, invalid);
    engine.process(&input, &input, &left, &right, test_settings);
    for (left, right) |l, r| {
        try std.testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
    }
}

test "reported tail reaches exact silence" {
    const sample_rate = 48_000;
    var engine = try Engine.init(sample_rate);
    var input: [256]f32 = @splat(0);
    var left: [256]f32 = undefined;
    var right: [256]f32 = undefined;
    input[0] = 1;
    engine.process(&input, &input, &left, &right, test_settings);
    input = @splat(0);
    var remaining: usize = tailSamples(sample_rate);
    while (remaining > 0) {
        const count = @min(remaining, input.len);
        engine.process(input[0..count], input[0..count], left[0..count], right[0..count], test_settings);
        remaining -= count;
    }
    engine.process(&input, &input, &left, &right, test_settings);
    for (left, right) |l, r| {
        try std.testing.expectEqual(@as(f32, 0), l);
        try std.testing.expectEqual(@as(f32, 0), r);
    }
}

test "block partitioning does not change output" {
    var whole = try Engine.init(48_000);
    var partitioned = try Engine.init(48_000);
    var input_left: [4096]f32 = undefined;
    var input_right: [4096]f32 = undefined;
    var whole_left: [4096]f32 = undefined;
    var whole_right: [4096]f32 = undefined;
    var split_left: [4096]f32 = undefined;
    var split_right: [4096]f32 = undefined;
    for (&input_left, &input_right, 0..) |*left, *right, i| {
        const position: f64 = @floatFromInt(i);
        left.* = @floatCast(0.6 * @sin(2.0 * std.math.pi * 733.0 * position / 48_000.0));
        right.* = @floatCast(0.4 * @sin(2.0 * std.math.pi * 1213.0 * position / 48_000.0));
    }
    whole.process(&input_left, &input_right, &whole_left, &whole_right, test_settings);
    var start: usize = 0;
    for ([_]usize{ 1, 17, 63, 511, 3, 997, 2504 }) |length| {
        const end = start + length;
        partitioned.process(
            input_left[start..end],
            input_right[start..end],
            split_left[start..end],
            split_right[start..end],
            test_settings,
        );
        start = end;
    }
    try std.testing.expectEqual(input_left.len, start);
    try std.testing.expectEqualSlices(f32, &whole_left, &split_left);
    try std.testing.expectEqualSlices(f32, &whole_right, &split_right);
}

test "in-place processing matches separate buffers" {
    var separate = try Engine.init(48_000);
    var in_place = try Engine.init(48_000);
    var source_left: [1024]f32 = undefined;
    var source_right: [1024]f32 = undefined;
    for (&source_left, &source_right, 0..) |*left, *right, i| {
        const position: f64 = @floatFromInt(i);
        left.* = @floatCast(@sin(2.0 * std.math.pi * 440.0 * position / 48_000.0));
        right.* = @floatCast(@sin(2.0 * std.math.pi * 880.0 * position / 48_000.0));
    }
    var expected_left: [1024]f32 = undefined;
    var expected_right: [1024]f32 = undefined;
    separate.process(&source_left, &source_right, &expected_left, &expected_right, test_settings);
    var actual_left = source_left;
    var actual_right = source_right;
    in_place.process(&actual_left, &actual_right, &actual_left, &actual_right, test_settings);
    try std.testing.expectEqualSlices(f32, &expected_left, &actual_left);
    try std.testing.expectEqualSlices(f32, &expected_right, &actual_right);
}

const all_modes = [_]Mode{ .soft, .hard };

fn testTone(buffer: []f32, frequency_hz: f64, sample_rate: f64) void {
    for (buffer, 0..) |*sample, i| {
        const position: f64 = @floatFromInt(i);
        sample.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * frequency_hz * position / sample_rate));
    }
}

fn maxStep(samples: []const f32) f64 {
    var worst: f64 = 0;
    for (samples[1..], samples[0 .. samples.len - 1]) |current, previous| {
        worst = @max(worst, @abs(@as(f64, current) - previous));
    }
    return worst;
}

test "every mode keeps silence bit-exact" {
    inline for (all_modes) |mode| {
        var engine = try Engine.init(48_000);
        var settings = test_settings;
        settings.mode = mode;
        var input: [4096]f32 = @splat(0);
        var left: [4096]f32 = undefined;
        var right: [4096]f32 = undefined;
        engine.process(&input, &input, &left, &right, settings);
        for (left, right) |l, r| {
            try std.testing.expectEqual(@as(f32, 0), l);
            try std.testing.expectEqual(@as(f32, 0), r);
        }
    }
}

test "switching modes never steps the output" {
    const sample_rate: f64 = 48_000;
    var input: [8192]f32 = undefined;
    var left: [8192]f32 = undefined;
    var right: [8192]f32 = undefined;
    testTone(&input, 220, sample_rate);

    var settled: [all_modes.len]f64 = undefined;
    inline for (all_modes, 0..) |mode, i| {
        var engine = try Engine.init(sample_rate);
        var settings = test_settings;
        settings.mode = mode;
        engine.process(&input, &input, &left, &right, settings);
        engine.process(&input, &input, &left, &right, settings);
        settled[i] = maxStep(&left);
    }

    inline for (all_modes, 0..) |from, i| {
        inline for (all_modes, 0..) |to, j| {
            if (from != to) {
                var engine = try Engine.init(sample_rate);
                var settings = test_settings;
                settings.mode = from;
                engine.process(&input, &input, &left, &right, settings);
                engine.process(&input, &input, &left, &right, settings);
                settings.mode = to;
                engine.process(&input, &input, &left, &right, settings);
                // A resampler restarted under the signal, or a crossfade that
                // jumps, shows up as a step far beyond what either mode reaches
                // on its own.
                try std.testing.expect(maxStep(&left) < 2.0 * @max(settled[i], settled[j]));
            }
        }
    }
}

test "reversing a switch before the fade completes stays continuous" {
    const sample_rate: f64 = 48_000;
    // One whole cycle per block, so repeating the block is itself continuous.
    var input: [128]f32 = undefined;
    var left: [128]f32 = undefined;
    var right: [128]f32 = undefined;
    testTone(&input, sample_rate / @as(f64, input.len), sample_rate);

    var reference: f64 = 0;
    inline for (all_modes) |mode| {
        var engine = try Engine.init(sample_rate);
        var settings = test_settings;
        settings.mode = mode;
        for (0..12) |block| {
            engine.process(&input, &input, &left, &right, settings);
            if (block > 0) reference = @max(reference, maxStep(&left));
        }
    }

    var engine = try Engine.init(sample_rate);
    var settings = test_settings;
    var worst: f64 = 0;
    // Each block is far shorter than the 20 ms fade, so every switch reverses
    // one that is still running.
    for (0..12) |block| {
        settings.mode = if (block % 2 == 0) .hard else .soft;
        engine.process(&input, &input, &left, &right, settings);
        if (block > 0) worst = @max(worst, maxStep(&left));
    }
    try std.testing.expect(worst < 2.0 * reference);
}

test {
    std.testing.refAllDecls(@This());
}
