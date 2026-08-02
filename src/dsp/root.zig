const engine = @import("engine.zig");
const oversampler = @import("oversampler.zig");

pub const Engine = engine.Engine;
pub const Settings = engine.Settings;
pub const min_sample_rate = engine.min_sample_rate;
pub const max_sample_rate = engine.max_sample_rate;
pub const latency_samples = engine.latency_samples;
pub const tailSamples = engine.tailSamples;
pub const Mode = oversampler.Mode;
pub const modeFromIndex = oversampler.modeFromIndex;
pub const oversample_factor = oversampler.oversample_factor;
pub const shape = oversampler.shape;
pub const Shaper = oversampler.Shaper;
pub const linearChainResponseDb = oversampler.linearChainResponseDb;

test {
    _ = @import("filter.zig");
    _ = @import("oversampler.zig");
}
