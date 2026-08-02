const std = @import("std");
const vst3 = @import("vst3abi");
const iface = vst3.interfaces;
const t = vst3.types;

const block_size = 512;
const sample_rate: f64 = 48_000;

fn check(condition: bool, comptime message: []const u8) void {
    if (condition) return;
    std.debug.print("FAIL: " ++ message ++ "\n", .{});
    std.process.exit(1);
}

/// Minimal host-side IBStream so the harness can drive getState and setState
/// across the shared-library boundary the way a real host does.
const MemoryStream = struct {
    stream: iface.IBStream,
    bytes: [256]u8 = @splat(0),
    len: usize = 0,
    pos: usize = 0,

    const vtable = iface.IBStream.VTable{
        .base = .{ .queryInterface = queryInterface, .addRef = addRef, .release = release },
        .read = read,
        .write = write,
        .seek = seek,
        .tell = tell,
    };

    fn init() MemoryStream {
        return .{ .stream = .{ .vtable = &vtable } };
    }

    fn from(stream: *iface.IBStream) *MemoryStream {
        return @alignCast(@fieldParentPtr("stream", stream));
    }

    fn queryInterface(unk: *iface.FUnknown, iid: *const t.TUID, obj: *?*anyopaque) callconv(.c) t.tresult {
        if (t.iidEql(iid, &iface.FUnknown.iid) or t.iidEql(iid, &iface.IBStream.iid)) {
            obj.* = unk;
            return t.kResultOk;
        }
        obj.* = null;
        return t.kNoInterface;
    }

    fn addRef(unk: *iface.FUnknown) callconv(.c) u32 {
        _ = unk;
        return 1;
    }

    fn release(unk: *iface.FUnknown) callconv(.c) u32 {
        _ = unk;
        return 1;
    }

    fn read(stream: *iface.IBStream, buffer: ?*anyopaque, count: i32, read_out: ?*i32) callconv(.c) t.tresult {
        const self = from(stream);
        const dst = @as([*]u8, @ptrCast(buffer orelse return t.kInvalidArgument));
        if (count < 0) return t.kInvalidArgument;
        const n = @min(@as(usize, @intCast(count)), self.len - self.pos);
        @memcpy(dst[0..n], self.bytes[self.pos..][0..n]);
        self.pos += n;
        if (read_out) |out| out.* = @intCast(n);
        return t.kResultOk;
    }

    fn write(stream: *iface.IBStream, buffer: ?*anyopaque, count: i32, written_out: ?*i32) callconv(.c) t.tresult {
        const self = from(stream);
        const src = @as([*]const u8, @ptrCast(buffer orelse return t.kInvalidArgument));
        if (count < 0) return t.kInvalidArgument;
        const n = @min(@as(usize, @intCast(count)), self.bytes.len - self.pos);
        @memcpy(self.bytes[self.pos..][0..n], src[0..n]);
        self.pos += n;
        self.len = @max(self.len, self.pos);
        if (written_out) |out| out.* = @intCast(n);
        return t.kResultOk;
    }

    fn seek(stream: *iface.IBStream, offset: i64, mode: i32, result_out: ?*i64) callconv(.c) t.tresult {
        const self = from(stream);
        const base: i64 = switch (mode) {
            0 => 0,
            1 => @intCast(self.pos),
            2 => @intCast(self.len),
            else => return t.kInvalidArgument,
        };
        const target = base + offset;
        if (target < 0 or target > self.bytes.len) return t.kInvalidArgument;
        self.pos = @intCast(target);
        if (result_out) |out| out.* = target;
        return t.kResultOk;
    }

    fn tell(stream: *iface.IBStream, result_out: ?*i64) callconv(.c) t.tresult {
        if (result_out) |out| out.* = @intCast(from(stream).pos);
        return t.kResultOk;
    }
};

fn fillSine(left: []f32, right: []f32, position: i64) void {
    for (left, right, 0..) |*l, *r, i| {
        const phase = 2.0 * std.math.pi * 997.0 *
            @as(f64, @floatFromInt(position + @as(i64, @intCast(i)))) / sample_rate;
        l.* = @floatCast(0.65 * @sin(phase));
        r.* = l.*;
    }
}

/// Mode is the only stepped list parameter, so its metadata and its string
/// mapping are worth checking across the shared-library boundary.
fn checkModeParameter(controller: *iface.IEditController) void {
    var info: iface.ParameterInfo = undefined;
    check(controller.vtable.getParameterInfo(controller, 6, &info) == t.kResultOk, "mode parameter info");
    check(info.stepCount == 1, "mode step count");
    check(info.flags & iface.ParameterFlags.kIsList != 0, "mode list flag");
    check(info.defaultNormalizedValue == 0, "mode default");
    for ([_]f64{ 0, 1 }) |normalized| {
        var text: t.String128 = @splat(0);
        check(
            controller.vtable.getParamStringByValue(controller, info.id, normalized, &text) == t.kResultOk,
            "mode string by value",
        );
        check(text[0] != 0, "mode string is not empty");
        var round_trip: f64 = -1;
        check(
            controller.vtable.getParamValueByString(controller, info.id, &text, &round_trip) == t.kResultOk,
            "mode value by string",
        );
        check(round_trip == normalized, "mode string round trip");
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.skip();
    const library_path = args.next() orelse return error.MissingLibrary;
    var library = try std.DynLib.open(library_path);
    defer library.close();
    const get_factory = library.lookup(
        *const fn () callconv(.c) ?*iface.IPluginFactory,
        "GetPluginFactory",
    ) orelse return error.MissingFactory;

    const factory = get_factory() orelse return error.NullFactory;
    check(factory.vtable.countClasses(factory) == 1, "class count");
    var class_info: iface.PClassInfo = undefined;
    check(factory.vtable.getClassInfo(factory, 0, &class_info) == t.kResultOk, "class info");
    check(std.mem.eql(u8, "ecart", std.mem.sliceTo(&class_info.name, 0)), "class name");

    var object: ?*anyopaque = null;
    check(factory.vtable.createInstance(
        factory,
        @ptrCast(&class_info.cid),
        @ptrCast(&iface.IComponent.iid),
        &object,
    ) == t.kResultOk, "component creation");
    const component: *iface.IComponent = @ptrCast(@alignCast(object.?));

    var processor_object: ?*anyopaque = null;
    check(component.vtable.base.base.queryInterface(
        @ptrCast(component),
        &iface.IAudioProcessor.iid,
        &processor_object,
    ) == t.kResultOk, "processor query");
    const processor: *iface.IAudioProcessor = @ptrCast(@alignCast(processor_object.?));
    var controller_object: ?*anyopaque = null;
    check(component.vtable.base.base.queryInterface(
        @ptrCast(component),
        &iface.IEditController.iid,
        &controller_object,
    ) == t.kResultOk, "controller query");
    const controller: *iface.IEditController = @ptrCast(@alignCast(controller_object.?));

    check(component.vtable.base.initialize(@ptrCast(component), null) == t.kResultOk, "initialize");
    check(controller.vtable.getParameterCount(controller) == 7, "parameter count");
    checkModeParameter(controller);
    check(processor.vtable.canProcessSampleSize(processor, iface.SymbolicSampleSizes.kSample32) == t.kResultOk, "f32 support");
    check(processor.vtable.canProcessSampleSize(processor, iface.SymbolicSampleSizes.kSample64) == t.kResultFalse, "f64 rejection");
    check(processor.vtable.getLatencySamples(processor) == 32, "reported latency");
    check(processor.vtable.getTailSamples(processor) > 32, "reported filter tail");

    var mono = [_]u64{iface.SpeakerArr.kMono};
    var stereo = [_]u64{iface.SpeakerArr.kStereo};
    check(processor.vtable.setBusArrangements(processor, &mono, 1, &stereo, 1) == t.kResultOk, "mono to stereo arrangement");

    var setup: iface.ProcessSetup = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample32,
        .maxSamplesPerBlock = block_size,
        .sampleRate = sample_rate,
    };
    check(processor.vtable.setupProcessing(processor, &setup) == t.kResultOk, "processing setup");
    check(component.vtable.setActive(component, 1) == t.kResultOk, "activation");
    check(processor.vtable.setProcessing(processor, 1) == t.kResultOk, "processing start");

    var input_left: [block_size]f32 = @splat(0);
    var input_right: [block_size]f32 = @splat(0);
    var output_left: [block_size]f32 = undefined;
    var output_right: [block_size]f32 = undefined;
    var input_channels = [2]?[*]f32{ &input_left, &input_right };
    var output_channels = [2]?[*]f32{ &output_left, &output_right };
    var input_bus: iface.AudioBusBuffers = .{
        .numChannels = 1,
        .silenceFlags = 1,
        .buffers = .{ .channelBuffers32 = &input_channels },
    };
    var output_bus: iface.AudioBusBuffers = .{
        .numChannels = 2,
        .silenceFlags = 0,
        .buffers = .{ .channelBuffers32 = &output_channels },
    };
    var data: iface.ProcessData = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample32,
        .numSamples = block_size,
        .numInputs = 1,
        .numOutputs = 1,
        .inputs = @ptrCast(&input_bus),
        .outputs = @ptrCast(&output_bus),
        .inputParameterChanges = null,
        .outputParameterChanges = null,
        .inputEvents = null,
        .outputEvents = null,
        .processContext = null,
    };

    check(processor.vtable.process(processor, &data) == t.kResultOk, "silence processing");
    check(output_bus.silenceFlags == 3, "silence flags");
    for (output_left, output_right) |left, right| {
        check(left == 0 and right == 0, "silence equilibrium");
    }

    var position: i64 = 0;
    var side_energy: f64 = 0;
    var mid_energy: f64 = 0;
    for (0..48) |_| {
        fillSine(&input_left, &input_right, position);
        input_bus.silenceFlags = 0;
        check(processor.vtable.process(processor, &data) == t.kResultOk, "audio processing");
        for (output_left, output_right) |left, right| {
            check(std.math.isFinite(left) and std.math.isFinite(right), "finite output");
            const side = @as(f64, left) - right;
            const mid = @as(f64, left) + right;
            side_energy += side * side;
            mid_energy += mid * mid;
        }
        position += block_size;
    }
    check(mid_energy > 1, "audible output");
    check(side_energy > mid_energy * 1e-5, "mono input generated stereo side");

    check(processor.vtable.setProcessing(processor, 0) == t.kResultOk, "mono processing stop");
    check(component.vtable.setActive(component, 0) == t.kResultOk, "mono deactivation");
    check(processor.vtable.setBusArrangements(processor, &stereo, 1, &stereo, 1) == t.kResultOk, "stereo arrangement");
    input_bus.numChannels = 2;
    check(component.vtable.setActive(component, 1) == t.kResultOk, "stereo activation");
    check(processor.vtable.setProcessing(processor, 1) == t.kResultOk, "stereo processing start");
    check(controller.vtable.setParamNormalized(controller, 0, 1) == t.kResultOk, "bypass parameter");
    for (0..24) |_| {
        fillSine(&input_left, &input_right, position);
        check(processor.vtable.process(processor, &data) == t.kResultOk, "bypass processing");
        position += block_size;
    }
    for (32..block_size) |i| {
        check(@abs(output_left[i] - input_left[i - 32]) < 1e-6, "latency-compensated bypass");
        check(@abs(output_right[i] - input_right[i - 32]) < 1e-6, "stereo bypass");
    }

    // Bypass off, so the decay under test below is the wet path's own tail
    // rather than the dry delay line flushing.
    check(controller.vtable.setParamNormalized(controller, 0, 0) == t.kResultOk, "bypass off");
    for (0..8) |_| {
        fillSine(&input_left, &input_right, position);
        check(processor.vtable.process(processor, &data) == t.kResultOk, "wet processing");
        position += block_size;
    }

    // A host may keep pulling blocks after switching the input bus off. The
    // plugin reports a multi-second tail, so it has to keep sounding.
    input_channels[0] = null;
    input_channels[1] = null;
    check(processor.vtable.process(processor, &data) == t.kResultOk, "input-less processing");
    check(output_bus.silenceFlags == 0, "tail keeps sounding without input");
    input_channels[0] = &input_left;
    input_channels[1] = &input_right;

    // State round trip through the host's stream.
    var saved = MemoryStream.init();
    check(controller.vtable.setParamNormalized(controller, 1, 0.75) == t.kResultOk, "drive set");
    check(component.vtable.getState(component, &saved.stream) == t.kResultOk, "state save");
    check(saved.len > 0, "state is not empty");
    check(controller.vtable.setParamNormalized(controller, 1, 0.125) == t.kResultOk, "drive changed");
    saved.pos = 0;
    check(component.vtable.setState(component, &saved.stream) == t.kResultOk, "state restore");
    check(controller.vtable.getParamNormalized(controller, 1) == 0.75, "restored parameter");

    // A blob this build did not write must be reported as unusable and must
    // leave the live parameters alone.
    var foreign = MemoryStream.init();
    const junk = "not an ecart state blob at all";
    @memcpy(foreign.bytes[0..junk.len], junk);
    foreign.len = junk.len;
    check(component.vtable.setState(component, &foreign.stream) == t.kResultFalse, "foreign state rejected");
    check(controller.vtable.getParamNormalized(controller, 1) == 0.75, "foreign state left parameters intact");

    check(component.vtable.base.terminate(@ptrCast(component)) == t.kResultOk, "terminate");
    _ = controller.vtable.base.base.release(@ptrCast(controller));
    _ = processor.vtable.base.release(@ptrCast(processor));
    check(component.vtable.base.base.release(@ptrCast(component)) == 0, "final release");
    std.debug.print("integration OK\n", .{});
}
