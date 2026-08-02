const std = @import("std");

pub const state_zero_threshold = 1e-30;

pub const Smoother = struct {
    current: f64 = 0,
    target: f64 = 0,
    coefficient: f64,
    initialized: bool = false,

    pub fn init(sample_rate: f64, seconds: f64) Smoother {
        return .{ .coefficient = @exp(-1.0 / (sample_rate * seconds)) };
    }

    pub fn setTarget(self: *Smoother, value: f64) void {
        if (!self.initialized) {
            self.current = value;
            self.initialized = true;
        }
        self.target = value;
    }

    pub fn next(self: *Smoother) f64 {
        self.current = self.target + self.coefficient * (self.current - self.target);
        if (@abs(self.current - self.target) < 1e-12) self.current = self.target;
        return self.current;
    }

    pub fn reset(self: *Smoother) void {
        self.current = 0;
        self.target = 0;
        self.initialized = false;
    }
};

pub const DcBlocker = struct {
    x1: f64 = 0,
    y1: f64 = 0,
    pole: f64,

    pub fn init(sample_rate: f64, cutoff_hz: f64) !DcBlocker {
        try validateFrequency(sample_rate, cutoff_hz);
        return .{ .pole = @exp(-2.0 * std.math.pi * cutoff_hz / sample_rate) };
    }

    pub fn process(self: *DcBlocker, x: f64) f64 {
        const y = x - self.x1 + self.pole * self.y1;
        self.x1 = x;
        self.y1 = if (@abs(y) < state_zero_threshold) 0 else y;
        return self.y1;
    }

    pub fn reset(self: *DcBlocker) void {
        self.x1 = 0;
        self.y1 = 0;
    }
};

pub const Biquad = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    z1: f64 = 0,
    z2: f64 = 0,

    pub fn highPass(sample_rate: f64, cutoff_hz: f64, q: f64) !Biquad {
        try validateFrequency(sample_rate, cutoff_hz);
        if (!std.math.isFinite(q) or q <= 0) return error.InvalidFilterSpec;
        const omega = 2.0 * std.math.pi * cutoff_hz / sample_rate;
        const cosine = @cos(omega);
        const alpha = @sin(omega) / (2.0 * q);
        const a0 = 1.0 + alpha;
        return .{
            .b0 = (1.0 + cosine) * 0.5 / a0,
            .b1 = -(1.0 + cosine) / a0,
            .b2 = (1.0 + cosine) * 0.5 / a0,
            .a1 = -2.0 * cosine / a0,
            .a2 = (1.0 - alpha) / a0,
        };
    }

    pub fn process(self: *Biquad, x: f64) f64 {
        const y = self.b0 * x + self.z1;
        self.z1 = self.b1 * x - self.a1 * y + self.z2;
        self.z2 = self.b2 * x - self.a2 * y;
        if (@abs(self.z1) < state_zero_threshold) self.z1 = 0;
        if (@abs(self.z2) < state_zero_threshold) self.z2 = 0;
        return y;
    }

    pub fn reset(self: *Biquad) void {
        self.z1 = 0;
        self.z2 = 0;
    }
};

pub const FourthOrderHighPass = struct {
    a: Biquad,
    b: Biquad,

    pub fn init(sample_rate: f64, cutoff_hz: f64) !FourthOrderHighPass {
        const q = 1.0 / @sqrt(2.0);
        return .{
            .a = try Biquad.highPass(sample_rate, cutoff_hz, q),
            .b = try Biquad.highPass(sample_rate, cutoff_hz, q),
        };
    }

    pub fn process(self: *FourthOrderHighPass, x: f64) f64 {
        return self.b.process(self.a.process(x));
    }

    pub fn reset(self: *FourthOrderHighPass) void {
        self.a.reset();
        self.b.reset();
    }
};

fn validateFrequency(sample_rate: f64, cutoff_hz: f64) !void {
    if (!std.math.isFinite(sample_rate) or
        !std.math.isFinite(cutoff_hz) or
        sample_rate <= 0 or
        cutoff_hz <= 0 or
        cutoff_hz >= sample_rate * 0.5)
    {
        return error.InvalidFilterSpec;
    }
}

test "smoother converges without overshoot" {
    var smoother = Smoother.init(48_000, 0.005);
    smoother.setTarget(0);
    smoother.setTarget(1);
    var previous: f64 = 0;
    for (0..10_000) |_| {
        const value = smoother.next();
        try std.testing.expect(value >= previous and value <= 1);
        previous = value;
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1), previous, 1e-12);
}

test "dc blocker rejects a constant" {
    var blocker = try DcBlocker.init(48_000, 5);
    var output: f64 = 0;
    for (0..96_000) |_| output = blocker.process(0.5);
    try std.testing.expect(@abs(output) < 1e-12);
}

test "side high-pass rejects bass" {
    var filter = try FourthOrderHighPass.init(48_000, 160);
    var low_energy: f64 = 0;
    var high_energy: f64 = 0;
    for (0..96_000) |i| {
        const t: f64 = @floatFromInt(i);
        const low = filter.process(@sin(2.0 * std.math.pi * 40.0 * t / 48_000.0));
        if (i >= 48_000) low_energy += low * low;
    }
    filter.reset();
    for (0..96_000) |i| {
        const t: f64 = @floatFromInt(i);
        const high = filter.process(@sin(2.0 * std.math.pi * 1000.0 * t / 48_000.0));
        if (i >= 48_000) high_energy += high * high;
    }
    try std.testing.expect(10.0 * std.math.log10(low_energy / high_energy) < -45.0);
}

test "filter constructors reject invalid specifications" {
    try std.testing.expectError(error.InvalidFilterSpec, DcBlocker.init(0, 5));
    try std.testing.expectError(error.InvalidFilterSpec, DcBlocker.init(48_000, 24_000));
    try std.testing.expectError(error.InvalidFilterSpec, Biquad.highPass(48_000, 160, 0));
    try std.testing.expectError(error.InvalidFilterSpec, FourthOrderHighPass.init(320, 160));
}
