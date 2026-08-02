const std = @import("std");
const dsp = @import("dsp");

const block_size = 512;
const benchmark_seconds = 3;
const benchmark_trials = 3;

fn benchmark(init: std.process.Init, mode: dsp.Mode, sample_rate: f64) !f64 {
    var engine = try dsp.Engine.init(sample_rate);
    var input_left: [block_size]f32 = undefined;
    var input_right: [block_size]f32 = undefined;
    var output_left: [block_size]f32 = undefined;
    var output_right: [block_size]f32 = undefined;
    const total_samples: usize = @intFromFloat(sample_rate * benchmark_seconds);
    const settings: dsp.Settings = .{
        .enabled = true,
        .mode = mode,
        .drive_db = 18,
        .bias = 0.45,
        .width = 1.5,
        .mix = 1,
        .output_db = -6,
    };
    for (0..block_size) |i| {
        const position: f64 = @floatFromInt(i);
        input_left[i] = @floatCast(
            0.46 * @sin(2.0 * std.math.pi * 997.0 * position / sample_rate) +
                0.19 * @sin(2.0 * std.math.pi * 7_919.0 * position / sample_rate),
        );
        input_right[i] = @floatCast(
            0.41 * @sin(2.0 * std.math.pi * 1_499.0 * position / sample_rate) -
                0.17 * @sin(2.0 * std.math.pi * 11_003.0 * position / sample_rate),
        );
    }
    var position: usize = 0;
    // Settle the mode crossfade so the measurement covers steady state only;
    // while it runs, both curves are evaluated and the cost is not
    // representative.
    var warmup: usize = 0;
    const warmup_samples: usize = @intFromFloat(0.05 * sample_rate);
    while (warmup < warmup_samples) : (warmup += block_size) {
        engine.process(&input_left, &input_right, &output_left, &output_right, settings);
    }
    const started = std.Io.Clock.Timestamp.now(init.io, .awake);
    while (position < total_samples) : (position += block_size) {
        engine.process(&input_left, &input_right, &output_left, &output_right, settings);
    }
    std.mem.doNotOptimizeAway(&output_left);
    std.mem.doNotOptimizeAway(&output_right);
    const elapsed_ns = started.untilNow(init.io).raw.toNanoseconds();
    return benchmark_seconds * @as(f64, @floatFromInt(std.time.ns_per_s)) /
        @as(f64, @floatFromInt(elapsed_ns));
}

const Branch = enum { mid, side };

fn aliasResidual(
    comptime mode: dsp.Mode,
    bin: usize,
    drive: f64,
    bias: f64,
    branch: Branch,
    oversampled: bool,
) f64 {
    const count = 16_384;
    const warmup = 4_096;
    var shaper: dsp.Shaper = .{};
    var total: f64 = 0;
    var sum: f64 = 0;
    var sine_projection: f64 = 0;
    var cosine_projection: f64 = 0;
    for (0..warmup + count) |i| {
        const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(bin)) *
            @as(f64, @floatFromInt(i)) / @as(f64, count);
        const input = 0.9 * @sin(phase);
        const output = if (oversampled) blk: {
            const shaped = shaper.process(mode, input, drive, bias);
            break :blk if (branch == .mid) shaped.mid else shaped.side;
        } else blk: {
            const positive = dsp.shape(mode, drive * input + bias);
            const negative = dsp.shape(mode, drive * input - bias);
            break :blk if (branch == .mid)
                0.5 * (positive + negative)
            else
                0.5 * (positive - negative) - dsp.shape(mode, bias);
        };
        if (i < warmup) continue;
        total += output * output;
        sum += output;
        if (branch == .mid) {
            sine_projection += output * @sin(phase);
            cosine_projection += output * @cos(phase);
        }
    }
    const n: f64 = @floatFromInt(count);
    const dc_energy = sum * sum / n;
    const fundamental_energy = 2.0 *
        (sine_projection * sine_projection + cosine_projection * cosine_projection) / n;
    const residual_energy = @max(total - dc_energy - fundamental_energy, 1e-30);
    const input_energy = 0.5 * 0.9 * 0.9 * n;
    return 10.0 * std.math.log10(residual_energy / input_energy);
}

const AliasGate = struct {
    worst_db: f64 = -std.math.inf(f64),
    worst_improvement_db: f64 = std.math.inf(f64),

    fn include(self: *AliasGate, native_db: f64, oversampled_db: f64) void {
        self.worst_db = @max(self.worst_db, oversampled_db);
        self.worst_improvement_db = @min(self.worst_improvement_db, native_db - oversampled_db);
    }
};

/// `floor_db` is the absolute residual the mode is allowed to leave. The
/// improvement bar is common to both modes: whatever the curve generates,
/// oversampling has to buy the same amount over running it at the host rate.
fn runAliasGate(comptime mode: dsp.Mode, floor_db: f64) !void {
    var mid: AliasGate = .{};
    var side: AliasGate = .{};
    for ([_]usize{ 4_700, 5_700, 6_800 }) |bin| {
        for ([_]f64{ 2, 5, 16 }) |drive| {
            for ([_]f64{ 0, 0.4, 0.75 }) |bias| {
                const native_mid = aliasResidual(mode, bin, drive, bias, .mid, false);
                const oversampled_mid = aliasResidual(mode, bin, drive, bias, .mid, true);
                mid.include(native_mid, oversampled_mid);
                if (bias == 0) continue;
                const native_side = aliasResidual(mode, bin, drive, bias, .side, false);
                const oversampled_side = aliasResidual(mode, bin, drive, bias, .side, true);
                side.include(native_side, oversampled_side);
            }
        }
    }
    std.debug.print(
        "alias sweep {s: <5}: mid {d: >5.1} dBFS ({d:.1} dB better), side {d: >5.1} dBFS ({d:.1} dB better)\n",
        .{ @tagName(mode), mid.worst_db, mid.worst_improvement_db, side.worst_db, side.worst_improvement_db },
    );
    if (mid.worst_db > floor_db or
        side.worst_db > floor_db or
        mid.worst_improvement_db < 24 or
        side.worst_improvement_db < 24)
    {
        return error.AliasGateFailed;
    }
}

pub fn main(init: std.process.Init) !void {
    {
        const passband_db = dsp.linearChainResponseDb(20_000, 48_000);
        const stopband_db = dsp.linearChainResponseDb(28_000, 48_000);
        std.debug.print("resampler {d: >3}x: 20 kHz {d:.3} dB, 28 kHz image {d:.1} dB\n", .{
            dsp.oversample_factor,
            passband_db,
            stopband_db,
        });
        if (passband_db < -1 or stopband_db > -70) return error.ResamplerGateFailed;
    }

    try runAliasGate(.soft, -40);
    try runAliasGate(.hard, -40);

    // Hard shares soft's resampler and its curve is strictly cheaper, so soft
    // is the worst case. It is timed anyway, because a curve is cheap to
    // evaluate next to the filters and the assumption is worth checking.
    inline for ([_]dsp.Mode{ .soft, .hard }) |mode| {
        for ([_]f64{ 48_000, 96_000, 192_000 }) |sample_rate| {
            var trials: [benchmark_trials]f64 = undefined;
            for (&trials) |*trial| trial.* = try benchmark(init, mode, sample_rate);
            const minimum_trial = @min(trials[0], @min(trials[1], trials[2]));
            const maximum_trial = @max(trials[0], @max(trials[1], trials[2]));
            const realtime = trials[0] + trials[1] + trials[2] - minimum_trial - maximum_trial;
            std.debug.print(
                "{s: <5}{d: >7.0} Hz: {d: >7.1}x realtime median ({d:.1}-{d:.1})\n",
                .{ @tagName(mode), sample_rate, realtime, minimum_trial, maximum_trial },
            );
            const gate_minimum: f64 = if (sample_rate <= 48_000) 20 else if (sample_rate <= 96_000) 10 else 5;
            if (realtime < gate_minimum) return error.PerformanceGateFailed;
        }
    }
}
