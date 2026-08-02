const std = @import("std");
const params = @import("params");
const dsp = @import("dsp");
const vst3 = @import("vst3abi");
const iface = vst3.interfaces;
const t = vst3.types;

pub const class_id = t.uid(0x45434152, 0x54000001, 0xA1E4C703, 0x91B82D6F);

const state_magic = "ECAR";
const state_version: u16 = 1;
const state_header_size = 8;
const state_record_size = @sizeOf(u32) + @sizeOf(f64);
const state_size = state_header_size + params.ids.len * state_record_size;

fn decodeState(state: *params.ParamState, bytes: []const u8) bool {
    if (bytes.len < state_header_size or !std.mem.eql(u8, bytes[0..4], state_magic)) return false;
    if (std.mem.readInt(u16, bytes[4..6], .little) != state_version) return false;
    const count: usize = std.mem.readInt(u16, bytes[6..8], .little);
    const required = state_header_size + count * state_record_size;
    if (bytes.len < required) return false;

    var candidate = params.ParamState.init();
    for (0..count) |index| {
        const start = state_header_size + index * state_record_size;
        const id = std.mem.readInt(u32, bytes[start..][0..4], .little);
        const bits = std.mem.readInt(u64, bytes[start + 4 ..][0..8], .little);
        var known = false;
        for (params.ids) |known_id| {
            if (id == known_id) {
                known = true;
                break;
            }
        }
        if (known and !candidate.setNormalized(id, @bitCast(bits))) return false;
    }
    for (params.ids) |id| {
        _ = state.setNormalized(id, candidate.getNormalized(id));
    }
    return true;
}

fn readState(state: *params.ParamState, stream_o: ?*iface.IBStream) t.tresult {
    const stream = stream_o orelse return t.kResultFalse;
    var bytes: [state_size]u8 = undefined;
    var total: usize = 0;
    while (total < bytes.len) {
        var count: i32 = 0;
        const remaining: i32 = @intCast(bytes.len - total);
        const result = stream.vtable.read(stream, bytes[total..].ptr, remaining, &count);
        if (count < 0) return t.kResultFalse;
        if (count == 0) break;
        total += @min(@as(usize, @intCast(count)), bytes.len - total);
        if (result != t.kResultOk and result != t.kResultFalse) return result;
    }
    return if (decodeState(state, bytes[0..total])) t.kResultOk else t.kResultFalse;
}

fn writeState(state: *const params.ParamState, stream_o: ?*iface.IBStream) t.tresult {
    const stream = stream_o orelse return t.kResultFalse;
    var bytes = encodeState(state);
    var total: usize = 0;
    while (total < bytes.len) {
        var count: i32 = 0;
        const remaining: i32 = @intCast(bytes.len - total);
        const result = stream.vtable.write(stream, bytes[total..].ptr, remaining, &count);
        if (result != t.kResultOk or count <= 0) return t.kResultFalse;
        total += @min(@as(usize, @intCast(count)), bytes.len - total);
    }
    return t.kResultOk;
}

fn encodeState(state: *const params.ParamState) [state_size]u8 {
    var bytes: [state_size]u8 = undefined;
    @memcpy(bytes[0..4], state_magic);
    std.mem.writeInt(u16, bytes[4..6], state_version, .little);
    std.mem.writeInt(u16, bytes[6..8], params.ids.len, .little);
    for (params.ids, 0..) |id, index| {
        const start = state_header_size + index * state_record_size;
        std.mem.writeInt(u32, bytes[start..][0..4], id, .little);
        std.mem.writeInt(
            u64,
            bytes[start + 4 ..][0..8],
            @bitCast(state.getNormalized(id)),
            .little,
        );
    }
    return bytes;
}

fn writeStr128(dst: *t.String128, ascii: []const u8) void {
    @memset(dst, 0);
    for (ascii, 0..) |ch, i| {
        if (i >= dst.len - 1) break;
        dst[i] = ch;
    }
}

/// Single-component plugin: processor and controller in one object.
pub const Component = struct {
    comp: iface.IComponent,
    proc: iface.IAudioProcessor,
    ctrl: iface.IEditController,
    ctx_req: iface.IProcessContextRequirements,
    refcount: std.atomic.Value(u32),
    alloc: std.mem.Allocator,
    state: params.ParamState,
    engine: ?dsp.Engine,
    sample_rate: f64,
    input_channels: i32,

    pub fn create(alloc: std.mem.Allocator) !*Component {
        const self = try alloc.create(Component);
        self.* = .{
            .comp = .{ .vtable = &comp_vtable },
            .proc = .{ .vtable = &proc_vtable },
            .ctrl = .{ .vtable = &ctrl_vtable },
            .ctx_req = .{ .vtable = &ctx_req_vtable },
            .refcount = std.atomic.Value(u32).init(1),
            .alloc = alloc,
            .state = params.ParamState.init(),
            .engine = null,
            .sample_rate = 44100,
            .input_channels = 2,
        };
        return self;
    }

    fn destroy(self: *Component) void {
        const alloc = self.alloc;
        alloc.destroy(self);
    }

    fn query(self: *Component, iid: *const t.TUID, obj: *?*anyopaque) t.tresult {
        const target: ?*anyopaque = blk: {
            if (t.iidEql(iid, &iface.FUnknown.iid) or
                t.iidEql(iid, &iface.IPluginBase.iid) or
                t.iidEql(iid, &iface.IComponent.iid)) break :blk @ptrCast(&self.comp);
            if (t.iidEql(iid, &iface.IAudioProcessor.iid)) break :blk @ptrCast(&self.proc);
            if (t.iidEql(iid, &iface.IEditController.iid)) break :blk @ptrCast(&self.ctrl);
            if (t.iidEql(iid, &iface.IProcessContextRequirements.iid)) break :blk @ptrCast(&self.ctx_req);
            break :blk null;
        };
        obj.* = target;
        if (target == null) return t.kNoInterface;
        _ = self.retain();
        return t.kResultOk;
    }

    fn retain(self: *Component) u32 {
        return self.refcount.fetchAdd(1, .monotonic) + 1;
    }

    fn releaseRef(self: *Component) u32 {
        const prev = self.refcount.fetchSub(1, .acq_rel);
        if (prev == 1) {
            self.destroy();
            return 0;
        }
        return prev - 1;
    }

    /// Per-interface FUnknown/IPluginBase thunks; this points at the embedded
    /// header, @fieldParentPtr recovers the Component.
    fn Thunk(comptime field_name: []const u8, comptime IfaceT: type) type {
        return struct {
            fn toComp(raw: anytype) *Component {
                const typed: *IfaceT = @ptrCast(@alignCast(raw));
                return @alignCast(@fieldParentPtr(field_name, typed));
            }
            fn queryInterface(unk: *iface.FUnknown, iid: *const t.TUID, obj: *?*anyopaque) callconv(.c) t.tresult {
                return toComp(unk).query(iid, obj);
            }
            fn addRef(unk: *iface.FUnknown) callconv(.c) u32 {
                return toComp(unk).retain();
            }
            fn release(unk: *iface.FUnknown) callconv(.c) u32 {
                return toComp(unk).releaseRef();
            }
            fn initialize(base: *iface.IPluginBase, context: ?*iface.FUnknown) callconv(.c) t.tresult {
                _ = base;
                _ = context;
                return t.kResultOk;
            }
            fn terminate(base: *iface.IPluginBase) callconv(.c) t.tresult {
                _ = base;
                return t.kResultOk;
            }
            fn unknown() iface.FUnknown.VTable {
                return .{ .queryInterface = queryInterface, .addRef = addRef, .release = release };
            }
            fn pluginBase() iface.IPluginBase.VTable {
                return .{ .base = unknown(), .initialize = initialize, .terminate = terminate };
            }
        };
    }

    const CompThunk = Thunk("comp", iface.IComponent);
    const ProcThunk = Thunk("proc", iface.IAudioProcessor);
    const CtrlThunk = Thunk("ctrl", iface.IEditController);
    const CtxReqThunk = Thunk("ctx_req", iface.IProcessContextRequirements);

    fn fromComp(self_i: *iface.IComponent) *Component {
        return @alignCast(@fieldParentPtr("comp", self_i));
    }
    fn fromProc(self_i: *iface.IAudioProcessor) *Component {
        return @alignCast(@fieldParentPtr("proc", self_i));
    }
    fn fromCtrl(self_i: *iface.IEditController) *Component {
        return @alignCast(@fieldParentPtr("ctrl", self_i));
    }

    // ---- IComponent ----
    const comp_vtable = iface.IComponent.VTable{
        .base = CompThunk.pluginBase(),
        .getControllerClassId = compGetControllerClassId,
        .setIoMode = compSetIoMode,
        .getBusCount = compGetBusCount,
        .getBusInfo = compGetBusInfo,
        .getRoutingInfo = compGetRoutingInfo,
        .activateBus = compActivateBus,
        .setActive = compSetActive,
        .setState = compSetState,
        .getState = compGetState,
    };

    fn compGetControllerClassId(self_i: *iface.IComponent, cid: *t.TUID) callconv(.c) t.tresult {
        _ = self_i;
        _ = cid;
        return t.kResultFalse; // no separate controller class
    }

    fn compSetIoMode(self_i: *iface.IComponent, mode: i32) callconv(.c) t.tresult {
        _ = self_i;
        _ = mode;
        return t.kResultOk;
    }

    fn compGetBusCount(self_i: *iface.IComponent, media_type: i32, dir: i32) callconv(.c) i32 {
        _ = self_i;
        if (media_type != iface.MediaTypes.kAudio) return 0;
        return if (dir == iface.BusDirections.kInput or dir == iface.BusDirections.kOutput) 1 else 0;
    }

    fn compGetBusInfo(self_i: *iface.IComponent, media_type: i32, dir: i32, index: i32, bus: *iface.BusInfo) callconv(.c) t.tresult {
        const self = fromComp(self_i);
        if (media_type != iface.MediaTypes.kAudio or index != 0) return t.kInvalidArgument;
        if (dir != iface.BusDirections.kInput and dir != iface.BusDirections.kOutput) return t.kInvalidArgument;
        bus.* = std.mem.zeroes(iface.BusInfo);
        bus.mediaType = iface.MediaTypes.kAudio;
        bus.direction = dir;
        bus.channelCount = if (dir == iface.BusDirections.kInput) self.input_channels else 2;
        bus.busType = iface.BusTypes.kMain;
        bus.flags = iface.BusFlags.kDefaultActive;
        writeStr128(&bus.name, if (dir == iface.BusDirections.kInput) "Input" else "Output");
        return t.kResultOk;
    }

    fn compGetRoutingInfo(self_i: *iface.IComponent, in_info: *iface.RoutingInfo, out_info: *iface.RoutingInfo) callconv(.c) t.tresult {
        _ = self_i;
        _ = in_info;
        _ = out_info;
        return t.kNotImplemented;
    }

    fn compActivateBus(self_i: *iface.IComponent, media_type: i32, dir: i32, index: i32, state: t.TBool) callconv(.c) t.tresult {
        _ = self_i;
        _ = state;
        if (media_type != iface.MediaTypes.kAudio or index != 0) return t.kInvalidArgument;
        if (dir != iface.BusDirections.kInput and dir != iface.BusDirections.kOutput) {
            return t.kInvalidArgument;
        }
        return t.kResultOk;
    }

    fn compSetActive(self_i: *iface.IComponent, state: t.TBool) callconv(.c) t.tresult {
        const self = fromComp(self_i);
        if (state != 0) {
            if (self.engine == null) {
                self.engine = dsp.Engine.init(self.sample_rate) catch return t.kInvalidArgument;
            }
        }
        if (self.engine) |*e| e.reset();
        return t.kResultOk;
    }

    fn compSetState(self_i: *iface.IComponent, stream_o: ?*iface.IBStream) callconv(.c) t.tresult {
        return readState(&fromComp(self_i).state, stream_o);
    }

    fn compGetState(self_i: *iface.IComponent, stream_o: ?*iface.IBStream) callconv(.c) t.tresult {
        return writeState(&fromComp(self_i).state, stream_o);
    }

    // ---- IAudioProcessor ----
    const proc_vtable = iface.IAudioProcessor.VTable{
        .base = ProcThunk.unknown(),
        .setBusArrangements = procSetBusArrangements,
        .getBusArrangement = procGetBusArrangement,
        .canProcessSampleSize = procCanProcessSampleSize,
        .getLatencySamples = procGetLatencySamples,
        .setupProcessing = procSetupProcessing,
        .setProcessing = procSetProcessing,
        .process = procProcess,
        .getTailSamples = procGetTailSamples,
    };

    fn procSetBusArrangements(self_i: *iface.IAudioProcessor, inputs: ?[*]u64, num_ins: i32, outputs: ?[*]u64, num_outs: i32) callconv(.c) t.tresult {
        const self = fromProc(self_i);
        if (num_ins != 1 or num_outs != 1) return t.kResultFalse;
        const ins = inputs orelse return t.kResultFalse;
        const outs = outputs orelse return t.kResultFalse;
        if (outs[0] != iface.SpeakerArr.kStereo) return t.kResultFalse;
        if (ins[0] == iface.SpeakerArr.kMono) {
            self.input_channels = 1;
            return t.kResultOk;
        }
        if (ins[0] == iface.SpeakerArr.kStereo) {
            self.input_channels = 2;
            return t.kResultOk;
        }
        return t.kResultFalse;
    }

    fn procGetBusArrangement(self_i: *iface.IAudioProcessor, dir: i32, index: i32, arr: *u64) callconv(.c) t.tresult {
        const self = fromProc(self_i);
        if (index != 0) return t.kInvalidArgument;
        if (dir == iface.BusDirections.kInput) {
            arr.* = if (self.input_channels == 1) iface.SpeakerArr.kMono else iface.SpeakerArr.kStereo;
        } else if (dir == iface.BusDirections.kOutput) {
            arr.* = iface.SpeakerArr.kStereo;
        } else {
            return t.kInvalidArgument;
        }
        return t.kResultOk;
    }

    fn procCanProcessSampleSize(self_i: *iface.IAudioProcessor, symbolic_size: i32) callconv(.c) t.tresult {
        _ = self_i;
        return if (symbolic_size == iface.SymbolicSampleSizes.kSample32) t.kResultOk else t.kResultFalse;
    }

    fn procGetLatencySamples(self_i: *iface.IAudioProcessor) callconv(.c) u32 {
        _ = self_i;
        return dsp.latency_samples;
    }

    fn procSetupProcessing(self_i: *iface.IAudioProcessor, setup: *iface.ProcessSetup) callconv(.c) t.tresult {
        const self = fromProc(self_i);
        if (setup.symbolicSampleSize != iface.SymbolicSampleSizes.kSample32 or
            !std.math.isFinite(setup.sampleRate) or
            setup.sampleRate < dsp.min_sample_rate or
            setup.sampleRate > dsp.max_sample_rate or
            setup.maxSamplesPerBlock <= 0)
        {
            return t.kInvalidArgument;
        }
        if (self.engine != null and self.sample_rate != setup.sampleRate) {
            self.engine = null;
        }
        self.sample_rate = setup.sampleRate;
        if (self.engine == null) {
            self.engine = dsp.Engine.init(self.sample_rate) catch return t.kInvalidArgument;
        }
        return t.kResultOk;
    }

    fn applyLastParameterChanges(self: *Component, changes: *iface.IParameterChanges) void {
        const count = changes.vtable.getParameterCount(changes);
        var qi: i32 = 0;
        while (qi < count) : (qi += 1) {
            const queue = changes.vtable.getParameterData(changes, qi) orelse continue;
            const points = queue.vtable.getPointCount(queue);
            if (points <= 0) continue;
            var offset: i32 = 0;
            var value: f64 = 0;
            if (queue.vtable.getPoint(queue, points - 1, &offset, &value) == t.kResultOk) {
                _ = self.state.setNormalized(queue.vtable.getParameterId(queue), value);
            }
        }
    }

    /// Allocation-free merge cursor for the host's per-parameter, sorted queues.
    /// VST 3 provides at most one queue per parameter, so a fixed-size array is
    /// sufficient and each automation point is visited only once.
    const ParameterChangesCursor = struct {
        const max_queues: usize = @intCast(params.param_count);

        queues: [max_queues]?*iface.IParamValueQueue = @splat(null),
        indices: [max_queues]i32 = @splat(0),

        fn init(changes: *iface.IParameterChanges) ParameterChangesCursor {
            var cursor: ParameterChangesCursor = .{};
            const count = @min(changes.vtable.getParameterCount(changes), params.param_count);
            var qi: i32 = 0;
            while (qi < count) : (qi += 1) {
                cursor.queues[@intCast(qi)] = changes.vtable.getParameterData(changes, qi);
            }
            return cursor;
        }

        fn readCurrent(self: *ParameterChangesCursor, queue_index: usize, offset: *i32, value: *f64) bool {
            const queue = self.queues[queue_index] orelse return false;
            const point_count = queue.vtable.getPointCount(queue);
            while (self.indices[queue_index] < point_count) {
                if (queue.vtable.getPoint(queue, self.indices[queue_index], offset, value) == t.kResultOk) {
                    return true;
                }
                self.indices[queue_index] += 1;
            }
            return false;
        }

        /// Consumes every point at or before `wanted_offset`, last one winning.
        /// Points strictly before it cannot occur for a spec-conforming sorted
        /// queue, but honoring them beats dropping them if a host misorders.
        fn applyAt(self: *ParameterChangesCursor, component: *Component, wanted_offset: i32) void {
            for (self.queues, 0..) |queue_o, qi| {
                const queue = queue_o orelse continue;
                while (true) {
                    var offset: i32 = 0;
                    var value: f64 = 0;
                    if (!self.readCurrent(qi, &offset, &value) or offset > wanted_offset) break;
                    self.indices[qi] += 1;
                    _ = component.state.setNormalized(queue.vtable.getParameterId(queue), value);
                }
            }
        }

        fn nextOffset(self: *ParameterChangesCursor, after: i32, num_samples: i32) ?i32 {
            var next: ?i32 = null;
            for (self.queues, 0..) |queue_o, qi| {
                if (queue_o == null) continue;
                while (true) {
                    var offset: i32 = 0;
                    var value: f64 = 0;
                    if (!self.readCurrent(qi, &offset, &value)) break;
                    if (offset <= after) {
                        self.indices[qi] += 1;
                        continue;
                    }
                    if (offset < num_samples and (next == null or offset < next.?)) next = offset;
                    break;
                }
            }
            return next;
        }
    };

    const silent_input: [128]f32 = @splat(0);

    fn processAudioRange(
        self: *Component,
        input: ?StereoInput,
        out_l: []f32,
        out_r: []f32,
        start: usize,
        end: usize,
    ) void {
        if (start == end) return;
        const snap = self.state.snapshot();
        const out_l_range = out_l[start..end];
        const out_r_range = out_r[start..end];
        if (self.engine) |*e| {
            const settings: dsp.Settings = .{
                .enabled = snap.enabled,
                .mode = dsp.modeFromIndex(snap.mode_index),
                .drive_db = snap.drive_db,
                .bias = snap.bias,
                .width = snap.width,
                .mix = snap.mix,
                .output_db = snap.output_db,
            };
            const in = input orelse {
                // Keep recursive state running when the input bus is inactive.
                var offset: usize = 0;
                while (offset < out_l_range.len) {
                    const chunk = @min(silent_input.len, out_l_range.len - offset);
                    e.process(
                        silent_input[0..chunk],
                        silent_input[0..chunk],
                        out_l_range[offset..][0..chunk],
                        out_r_range[offset..][0..chunk],
                        settings,
                    );
                    offset += chunk;
                }
                return;
            };
            e.process(in.left[start..end], in.right[start..end], out_l_range, out_r_range, settings);
        } else {
            const in = input orelse {
                @memset(out_l_range, 0);
                if (out_r_range.ptr != out_l_range.ptr) @memset(out_r_range, 0);
                return;
            };
            const in_l_range = in.left[start..end];
            const in_r_range = in.right[start..end];
            // @memcpy forbids aliasing; hosts may process in place.
            if (out_l_range.ptr != in_l_range.ptr) @memcpy(out_l_range, in_l_range);
            if (out_r_range.ptr != out_l_range.ptr and out_r_range.ptr != in_r_range.ptr) {
                @memcpy(out_r_range, in_r_range);
            }
        }
    }

    fn channelIsSilent(samples: []const f32) bool {
        for (samples) |sample| {
            if (sample != 0.0) return false;
        }
        return true;
    }

    fn outputSilenceFlags(out_l: []const f32, out_r: []const f32, channel_count: i32) u64 {
        var flags: u64 = 0;
        if (channelIsSilent(out_l)) flags |= 1;
        if (channel_count > 1 and channelIsSilent(out_r)) flags |= 2;
        return flags;
    }

    fn procSetProcessing(self_i: *iface.IAudioProcessor, state: t.TBool) callconv(.c) t.tresult {
        const self = fromProc(self_i);
        if (state != 0) {
            if (self.engine) |*e| e.reset();
        }
        return t.kResultOk;
    }

    const StereoInput = struct { left: []const f32, right: []const f32 };

    fn stereoInput(bus: *const iface.AudioBusBuffers, ns: usize) ?StereoInput {
        if (bus.numChannels < 1) return null;
        const channels = bus.buffers.channelBuffers32 orelse return null;
        const left = (channels[0] orelse return null)[0..ns];
        return .{
            .left = left,
            .right = if (bus.numChannels > 1 and channels[1] != null) channels[1].?[0..ns] else left,
        };
    }

    fn procProcess(self_i: *iface.IAudioProcessor, data: *iface.ProcessData) callconv(.c) t.tresult {
        const self = fromProc(self_i);

        if (data.symbolicSampleSize != iface.SymbolicSampleSizes.kSample32) {
            if (data.inputParameterChanges) |changes| self.applyLastParameterChanges(changes);
            return t.kInvalidArgument;
        }
        if (data.numSamples <= 0 or data.numOutputs < 1) {
            if (data.inputParameterChanges) |changes| self.applyLastParameterChanges(changes);
            return t.kResultOk;
        }
        const ns: usize = @intCast(data.numSamples);
        const outputs = data.outputs orelse return t.kResultOk;
        const out_bus = &outputs[0];
        if (out_bus.numChannels < 1) return t.kResultOk;
        const out_ch = out_bus.buffers.channelBuffers32 orelse return t.kResultOk;
        const out_l = (out_ch[0] orelse return t.kResultOk)[0..ns];
        const out_r = if (out_bus.numChannels > 1 and out_ch[1] != null) out_ch[1].?[0..ns] else out_l;
        const input: ?StereoInput = blk: {
            if (data.numInputs < 1) break :blk null;
            const inputs = data.inputs orelse break :blk null;
            break :blk stereoInput(&inputs[0], ns);
        };
        if (data.inputParameterChanges) |changes| {
            var cursor = ParameterChangesCursor.init(changes);
            cursor.applyAt(self, 0);
            var start: i32 = 0;
            while (start < data.numSamples) {
                const end = cursor.nextOffset(start, data.numSamples) orelse data.numSamples;
                self.processAudioRange(input, out_l, out_r, @intCast(start), @intCast(end));
                if (end == data.numSamples) break;
                cursor.applyAt(self, end);
                start = end;
            }
            // Preserve the final host value even for out-of-block points.
            self.applyLastParameterChanges(changes);
        } else {
            self.processAudioRange(input, out_l, out_r, 0, ns);
        }
        out_bus.silenceFlags = outputSilenceFlags(out_l, out_r, out_bus.numChannels);
        return t.kResultOk;
    }

    fn procGetTailSamples(self_i: *iface.IAudioProcessor) callconv(.c) u32 {
        return dsp.tailSamples(fromProc(self_i).sample_rate);
    }

    // ---- IEditController ----
    const ctrl_vtable = iface.IEditController.VTable{
        .base = CtrlThunk.pluginBase(),
        .setComponentState = ctrlSetComponentState,
        .setState = ctrlSetState,
        .getState = ctrlGetState,
        .getParameterCount = ctrlGetParameterCount,
        .getParameterInfo = ctrlGetParameterInfo,
        .getParamStringByValue = ctrlGetParamStringByValue,
        .getParamValueByString = ctrlGetParamValueByString,
        .normalizedParamToPlain = ctrlNormalizedParamToPlain,
        .plainParamToNormalized = ctrlPlainParamToNormalized,
        .getParamNormalized = ctrlGetParamNormalized,
        .setParamNormalized = ctrlSetParamNormalized,
        .setComponentHandler = ctrlSetComponentHandler,
        .createView = ctrlCreateView,
    };

    fn ctrlSetComponentState(self_i: *iface.IEditController, stream: ?*iface.IBStream) callconv(.c) t.tresult {
        return readState(&fromCtrl(self_i).state, stream);
    }

    fn ctrlSetState(self_i: *iface.IEditController, stream: ?*iface.IBStream) callconv(.c) t.tresult {
        return readState(&fromCtrl(self_i).state, stream);
    }

    fn ctrlGetState(self_i: *iface.IEditController, stream: ?*iface.IBStream) callconv(.c) t.tresult {
        return writeState(&fromCtrl(self_i).state, stream);
    }

    fn ctrlGetParameterCount(self_i: *iface.IEditController) callconv(.c) i32 {
        _ = self_i;
        return params.param_count;
    }

    fn ctrlGetParameterInfo(self_i: *iface.IEditController, index: i32, info: *iface.ParameterInfo) callconv(.c) t.tresult {
        _ = self_i;
        info.* = std.mem.zeroes(iface.ParameterInfo);
        switch (index) {
            0 => {
                info.id = params.id_bypass;
                writeStr128(&info.title, "Bypass");
                writeStr128(&info.shortTitle, "Byp");
                info.stepCount = 1;
                info.defaultNormalizedValue = 0.0;
                info.flags = iface.ParameterFlags.kCanAutomate | iface.ParameterFlags.kIsBypass;
            },
            1 => {
                info.id = params.id_drive;
                writeStr128(&info.title, "Drive");
                writeStr128(&info.shortTitle, "Drive");
                writeStr128(&info.units, "dB");
                info.stepCount = 0;
                info.defaultNormalizedValue = params.defaults[1];
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            2 => {
                info.id = params.id_bias;
                writeStr128(&info.title, "Bias");
                writeStr128(&info.shortTitle, "Bias");
                writeStr128(&info.units, "%");
                info.stepCount = 0;
                info.defaultNormalizedValue = params.defaults[2];
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            3 => {
                info.id = params.id_width;
                writeStr128(&info.title, "Width");
                writeStr128(&info.shortTitle, "Width");
                writeStr128(&info.units, "%");
                info.stepCount = 0;
                info.defaultNormalizedValue = params.defaults[3];
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            4 => {
                info.id = params.id_mix;
                writeStr128(&info.title, "Mix");
                writeStr128(&info.shortTitle, "Mix");
                writeStr128(&info.units, "%");
                info.stepCount = 0;
                info.defaultNormalizedValue = params.defaults[4];
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            5 => {
                info.id = params.id_output;
                writeStr128(&info.title, "Output");
                writeStr128(&info.shortTitle, "Out");
                writeStr128(&info.units, "dB");
                info.stepCount = 0;
                info.defaultNormalizedValue = params.defaults[5];
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            6 => {
                info.id = params.id_mode;
                writeStr128(&info.title, "Mode");
                writeStr128(&info.shortTitle, "Mode");
                info.stepCount = params.mode_step_count;
                info.defaultNormalizedValue = params.defaults[6];
                info.flags = iface.ParameterFlags.kCanAutomate | iface.ParameterFlags.kIsList;
            },
            else => return t.kInvalidArgument,
        }
        return t.kResultOk;
    }

    fn ctrlGetParamStringByValue(self_i: *iface.IEditController, id: u32, value: f64, string: *t.String128) callconv(.c) t.tresult {
        _ = self_i;
        switch (id) {
            params.id_bypass => writeStr128(string, if (value >= 0.5) "On" else "Off"),
            params.id_mode => writeStr128(string, params.mode_names[params.modeIndexFromNormalized(value)]),
            params.id_drive, params.id_output => {
                var buf: [16]u8 = undefined;
                const plain = if (id == params.id_drive)
                    params.driveFromNormalized(value)
                else
                    params.outputFromNormalized(value);
                const s = std.fmt.bufPrint(&buf, "{d:.1}", .{plain}) catch return t.kInternalError;
                writeStr128(string, s);
            },
            params.id_bias, params.id_width, params.id_mix => {
                var buf: [16]u8 = undefined;
                const plain = switch (id) {
                    params.id_bias, params.id_mix => std.math.clamp(value, 0, 1) * 100,
                    params.id_width => params.widthFromNormalized(value) * 100,
                    else => unreachable,
                };
                const s = std.fmt.bufPrint(&buf, "{d:.0}", .{plain}) catch return t.kInternalError;
                writeStr128(string, s);
            },
            else => return t.kInvalidArgument,
        }
        return t.kResultOk;
    }

    fn ctrlGetParamValueByString(self_i: *iface.IEditController, id: u32, string: ?[*]u16, value: *f64) callconv(.c) t.tresult {
        const text = string orelse return t.kInvalidArgument;
        var ascii: [128]u8 = undefined;
        var count: usize = 0;
        while (count < ascii.len) : (count += 1) {
            const code_unit = text[count];
            if (code_unit == 0) break;
            if (code_unit > 0x7F) return t.kResultFalse;
            ascii[count] = @intCast(code_unit);
        }
        if (count == ascii.len) return t.kResultFalse;
        const trimmed = std.mem.trim(u8, ascii[0..count], " \t");
        switch (id) {
            params.id_bypass => {
                if (std.ascii.eqlIgnoreCase(trimmed, "on")) {
                    value.* = 1;
                    return t.kResultOk;
                }
                if (std.ascii.eqlIgnoreCase(trimmed, "off")) {
                    value.* = 0;
                    return t.kResultOk;
                }
            },
            params.id_mode => {
                for (params.mode_names, 0..) |name, index| {
                    if (std.ascii.eqlIgnoreCase(trimmed, name)) {
                        value.* = params.modeIndexToNormalized(@intCast(index));
                        return t.kResultOk;
                    }
                }
            },
            params.id_drive, params.id_bias, params.id_width, params.id_mix, params.id_output => {},
            else => return t.kInvalidArgument,
        }
        const plain = std.fmt.parseFloat(f64, trimmed) catch return t.kResultFalse;
        if (!std.math.isFinite(plain)) return t.kResultFalse;
        value.* = std.math.clamp(ctrlPlainParamToNormalized(self_i, id, plain), 0, 1);
        return t.kResultOk;
    }

    fn ctrlNormalizedParamToPlain(self_i: *iface.IEditController, id: u32, value: f64) callconv(.c) f64 {
        _ = self_i;
        return switch (id) {
            params.id_drive => params.driveFromNormalized(value),
            params.id_bias, params.id_mix => value * 100,
            params.id_width => params.widthFromNormalized(value) * 100,
            params.id_output => params.outputFromNormalized(value),
            // A stepped parameter's plain value is its step index.
            params.id_mode => @floatFromInt(params.modeIndexFromNormalized(value)),
            else => value,
        };
    }

    fn ctrlPlainParamToNormalized(self_i: *iface.IEditController, id: u32, plain: f64) callconv(.c) f64 {
        _ = self_i;
        return switch (id) {
            params.id_drive => params.driveToNormalized(plain),
            params.id_bias, params.id_mix => std.math.clamp(plain / 100, 0, 1),
            params.id_width => params.widthToNormalized(plain / 100),
            params.id_output => params.outputToNormalized(plain),
            params.id_mode => params.modeIndexToNormalized(params.modeIndexFromPlain(plain)),
            else => plain,
        };
    }

    fn ctrlGetParamNormalized(self_i: *iface.IEditController, id: u32) callconv(.c) f64 {
        return fromCtrl(self_i).state.getNormalized(id);
    }

    fn ctrlSetParamNormalized(self_i: *iface.IEditController, id: u32, value: f64) callconv(.c) t.tresult {
        return if (fromCtrl(self_i).state.setNormalized(id, value)) t.kResultOk else t.kInvalidArgument;
    }

    fn ctrlSetComponentHandler(self_i: *iface.IEditController, handler: ?*iface.FUnknown) callconv(.c) t.tresult {
        _ = self_i;
        _ = handler;
        return t.kResultOk;
    }

    fn ctrlCreateView(self_i: *iface.IEditController, name: ?[*]const u8) callconv(.c) ?*anyopaque {
        _ = self_i;
        _ = name;
        return null; // no GUI; host shows its generic editor
    }

    // ---- IProcessContextRequirements ----
    const ctx_req_vtable = iface.IProcessContextRequirements.VTable{
        .base = CtxReqThunk.unknown(),
        .getProcessContextRequirements = ctxReqGet,
    };

    fn ctxReqGet(self_i: *iface.IProcessContextRequirements) callconv(.c) u32 {
        _ = self_i;
        return 0;
    }
};

// ---- Factory ----
fn copyAscii(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
}

/// Static singleton; refcounting is a no-op.
const Factory = struct {
    fn queryInterface(unk: *iface.FUnknown, iid: *const t.TUID, obj: *?*anyopaque) callconv(.c) t.tresult {
        if (t.iidEql(iid, &iface.FUnknown.iid) or
            t.iidEql(iid, &iface.IPluginFactory.iid) or
            t.iidEql(iid, &iface.IPluginFactory2.iid))
        {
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

    fn getFactoryInfo(self: *iface.IPluginFactory, info: *iface.PFactoryInfo) callconv(.c) t.tresult {
        _ = self;
        info.* = std.mem.zeroes(iface.PFactoryInfo);
        copyAscii(&info.vendor, "seachimes");
        info.flags = iface.FactoryFlags.kUnicode;
        return t.kResultOk;
    }

    fn countClasses(self: *iface.IPluginFactory) callconv(.c) i32 {
        _ = self;
        return 1;
    }

    fn getClassInfo(self: *iface.IPluginFactory, index: i32, info: *iface.PClassInfo) callconv(.c) t.tresult {
        _ = self;
        if (index != 0) return t.kInvalidArgument;
        info.* = std.mem.zeroes(iface.PClassInfo);
        info.cid = class_id;
        info.cardinality = iface.kManyInstances;
        copyAscii(&info.category, "Audio Module Class");
        copyAscii(&info.name, "ecart");
        return t.kResultOk;
    }

    fn createInstance(self: *iface.IPluginFactory, cid: ?[*]const u8, iid: ?[*]const u8, obj: *?*anyopaque) callconv(.c) t.tresult {
        _ = self;
        obj.* = null;
        const cid_p = cid orelse return t.kInvalidArgument;
        const iid_p = iid orelse return t.kInvalidArgument;
        const cid_t: *const t.TUID = @ptrCast(cid_p);
        if (!t.iidEql(cid_t, &class_id)) return t.kNoInterface;
        const c = Component.create(std.heap.smp_allocator) catch return t.kOutOfMemory;
        const iid_t: *const t.TUID = @ptrCast(iid_p);
        const res = c.query(iid_t, obj);
        _ = c.releaseRef(); // drop create ref; query added one on success
        return res;
    }

    fn getClassInfo2(self: *iface.IPluginFactory2, index: i32, info: *iface.PClassInfo2) callconv(.c) t.tresult {
        _ = self;
        if (index != 0) return t.kInvalidArgument;
        info.* = std.mem.zeroes(iface.PClassInfo2);
        info.cid = class_id;
        info.cardinality = iface.kManyInstances;
        copyAscii(&info.category, "Audio Module Class");
        copyAscii(&info.name, "ecart");
        copyAscii(&info.subCategories, "Fx|Distortion|Spatial");
        copyAscii(&info.vendor, "seachimes");
        copyAscii(&info.version, "0.1.0");
        copyAscii(&info.sdkVersion, "VST 3.8");
        return t.kResultOk;
    }

    const vtable = iface.IPluginFactory2.VTable{
        .base = .{
            .base = .{ .queryInterface = queryInterface, .addRef = addRef, .release = release },
            .getFactoryInfo = getFactoryInfo,
            .countClasses = countClasses,
            .getClassInfo = getClassInfo,
            .createInstance = createInstance,
        },
        .getClassInfo2 = getClassInfo2,
    };
};

var factory_instance = iface.IPluginFactory2{ .vtable = &Factory.vtable };

pub export fn GetPluginFactory() callconv(.c) ?*iface.IPluginFactory {
    return @ptrCast(&factory_instance);
}

// Module entry points for every OS; foreign ones are harmless.
export fn ModuleEntry(_: ?*anyopaque) callconv(.c) bool {
    return true;
}
export fn ModuleExit() callconv(.c) bool {
    return true;
}
export fn bundleEntry(_: ?*anyopaque) callconv(.c) bool {
    return true;
}
export fn bundleExit() callconv(.c) bool {
    return true;
}
export fn InitDll() callconv(.c) bool {
    return true;
}
export fn ExitDll() callconv(.c) bool {
    return true;
}

test "state format round trips by parameter id" {
    var source = params.ParamState.init();
    try std.testing.expect(source.setNormalized(params.id_drive, 0.73));
    try std.testing.expect(source.setNormalized(params.id_width, 0.21));
    const encoded = encodeState(&source);
    var restored = params.ParamState.init();
    try std.testing.expect(decodeState(&restored, &encoded));
    try std.testing.expectEqual(@as(f64, 0.73), restored.getNormalized(params.id_drive));
    try std.testing.expectEqual(@as(f64, 0.21), restored.getNormalized(params.id_width));
}

test "invalid state leaves defaults intact and is reported" {
    var state = params.ParamState.init();
    try std.testing.expect(!decodeState(&state, "bad state"));
    try std.testing.expectEqual(params.defaults[1], state.getNormalized(params.id_drive));
}

test "state decoding is transactional" {
    var state = params.ParamState.init();
    try std.testing.expect(state.setNormalized(params.id_drive, 0.73));

    var truncated = encodeState(&state);
    std.mem.writeInt(u16, truncated[6..8], 2, .little);
    try std.testing.expect(!decodeState(&state, truncated[0 .. state_header_size + state_record_size]));
    try std.testing.expectEqual(@as(f64, 0.73), state.getNormalized(params.id_drive));

    var invalid = encodeState(&state);
    const drive_record = state_header_size + state_record_size;
    std.mem.writeInt(u64, invalid[drive_record + 4 ..][0..8], @bitCast(std.math.nan(f64)), .little);
    try std.testing.expect(!decodeState(&state, &invalid));
    try std.testing.expectEqual(@as(f64, 0.73), state.getNormalized(params.id_drive));
}

test {
    std.testing.refAllDecls(@This());
}

const TestPoint = struct { offset: i32, value: f64 };

const TestQueue = struct {
    interface: iface.IParamValueQueue,
    id: u32,
    points: []const TestPoint,

    fn fromInterface(raw: *iface.IParamValueQueue) *TestQueue {
        return @alignCast(@fieldParentPtr("interface", raw));
    }
    fn query(raw: *iface.FUnknown, iid: *const t.TUID, object: *?*anyopaque) callconv(.c) t.tresult {
        _ = raw;
        _ = iid;
        object.* = null;
        return t.kNoInterface;
    }
    fn addRef(raw: *iface.FUnknown) callconv(.c) u32 {
        _ = raw;
        return 1;
    }
    fn release(raw: *iface.FUnknown) callconv(.c) u32 {
        _ = raw;
        return 1;
    }
    fn getParameterId(raw: *iface.IParamValueQueue) callconv(.c) u32 {
        return fromInterface(raw).id;
    }
    fn getPointCount(raw: *iface.IParamValueQueue) callconv(.c) i32 {
        return @intCast(fromInterface(raw).points.len);
    }
    fn getPoint(raw: *iface.IParamValueQueue, index: i32, offset: *i32, value: *f64) callconv(.c) t.tresult {
        const self = fromInterface(raw);
        if (index < 0 or index >= self.points.len) return t.kInvalidArgument;
        const point = self.points[@intCast(index)];
        offset.* = point.offset;
        value.* = point.value;
        return t.kResultOk;
    }
    fn addPoint(raw: *iface.IParamValueQueue, offset: i32, value: f64, index: *i32) callconv(.c) t.tresult {
        _ = raw;
        _ = offset;
        _ = value;
        _ = index;
        return t.kNotImplemented;
    }

    const vtable = iface.IParamValueQueue.VTable{
        .base = .{ .queryInterface = query, .addRef = addRef, .release = release },
        .getParameterId = getParameterId,
        .getPointCount = getPointCount,
        .getPoint = getPoint,
        .addPoint = addPoint,
    };
};

const TestChanges = struct {
    interface: iface.IParameterChanges,
    queue: *iface.IParamValueQueue,

    fn fromInterface(raw: *iface.IParameterChanges) *TestChanges {
        return @alignCast(@fieldParentPtr("interface", raw));
    }
    fn query(raw: *iface.FUnknown, iid: *const t.TUID, object: *?*anyopaque) callconv(.c) t.tresult {
        _ = raw;
        _ = iid;
        object.* = null;
        return t.kNoInterface;
    }
    fn addRef(raw: *iface.FUnknown) callconv(.c) u32 {
        _ = raw;
        return 1;
    }
    fn release(raw: *iface.FUnknown) callconv(.c) u32 {
        _ = raw;
        return 1;
    }
    fn getParameterCount(raw: *iface.IParameterChanges) callconv(.c) i32 {
        _ = raw;
        return 1;
    }
    fn getParameterData(raw: *iface.IParameterChanges, index: i32) callconv(.c) ?*iface.IParamValueQueue {
        if (index != 0) return null;
        return fromInterface(raw).queue;
    }
    fn addParameterData(raw: *iface.IParameterChanges, id: *const u32, index: *i32) callconv(.c) ?*iface.IParamValueQueue {
        _ = raw;
        _ = id;
        _ = index;
        return null;
    }

    const vtable = iface.IParameterChanges.VTable{
        .base = .{ .queryInterface = query, .addRef = addRef, .release = release },
        .getParameterCount = getParameterCount,
        .getParameterData = getParameterData,
        .addParameterData = addParameterData,
    };
};

test "component interfaces preserve ownership" {
    const component = try Component.create(std.testing.allocator);
    const unknown: *iface.FUnknown = @ptrCast(&component.comp);
    var object: ?*anyopaque = null;
    try std.testing.expectEqual(t.kResultOk, unknown.vtable.queryInterface(
        unknown,
        &iface.IAudioProcessor.iid,
        &object,
    ));
    const processor: *iface.IAudioProcessor = @ptrCast(@alignCast(object.?));
    try std.testing.expectEqual(@as(u32, dsp.latency_samples), processor.vtable.getLatencySamples(processor));
    _ = processor.vtable.base.release(@ptrCast(processor));
    try std.testing.expectEqual(@as(u32, 0), unknown.vtable.release(unknown));
}

test "controller metadata matches parameter mappings" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.ctrl.vtable.base.base.release(@ptrCast(&component.ctrl));
    const controller = &component.ctrl;
    try std.testing.expectEqual(params.param_count, controller.vtable.getParameterCount(controller));
    for (params.ids, 0..) |id, index| {
        var info: iface.ParameterInfo = undefined;
        try std.testing.expectEqual(t.kResultOk, controller.vtable.getParameterInfo(controller, @intCast(index), &info));
        try std.testing.expectEqual(id, info.id);
        try std.testing.expectEqual(params.defaults[index], info.defaultNormalizedValue);
        try std.testing.expect(info.flags & iface.ParameterFlags.kCanAutomate != 0);
    }
    try std.testing.expectEqual(@as(f64, 15), controller.vtable.normalizedParamToPlain(controller, params.id_drive, 0.5));
    try std.testing.expectEqual(@as(f64, 100), controller.vtable.normalizedParamToPlain(controller, params.id_width, 0.5));
    try std.testing.expectEqual(@as(f64, -6), controller.vtable.normalizedParamToPlain(controller, params.id_output, 0.5));
    try std.testing.expectEqual(t.kInvalidArgument, controller.vtable.setParamNormalized(controller, 99, 0.5));
}

test "automation cursor applies points at exact offsets" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.comp.vtable.base.base.release(@ptrCast(&component.comp));
    const points = [_]TestPoint{
        .{ .offset = 0, .value = 0.2 },
        .{ .offset = 17, .value = 0.8 },
        .{ .offset = 63, .value = 0.4 },
    };
    var queue = TestQueue{
        .interface = .{ .vtable = &TestQueue.vtable },
        .id = params.id_bias,
        .points = &points,
    };
    var changes = TestChanges{
        .interface = .{ .vtable = &TestChanges.vtable },
        .queue = &queue.interface,
    };
    var cursor = Component.ParameterChangesCursor.init(&changes.interface);
    cursor.applyAt(component, 0);
    try std.testing.expectEqual(@as(f64, 0.2), component.state.getNormalized(params.id_bias));
    try std.testing.expectEqual(@as(i32, 17), cursor.nextOffset(0, 64).?);
    cursor.applyAt(component, 17);
    try std.testing.expectEqual(@as(f64, 0.8), component.state.getNormalized(params.id_bias));
    try std.testing.expectEqual(@as(i32, 63), cursor.nextOffset(17, 64).?);
    cursor.applyAt(component, 63);
    try std.testing.expectEqual(@as(f64, 0.4), component.state.getNormalized(params.id_bias));
    try std.testing.expect(cursor.nextOffset(63, 64) == null);
}

test "a misordered queue still lands its values" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.comp.vtable.base.base.release(@ptrCast(&component.comp));
    // VST 3 requires sorted offsets. If a host breaks that, the value must
    // still reach the state rather than be silently dropped.
    const points = [_]TestPoint{
        .{ .offset = 32, .value = 0.8 },
        .{ .offset = 8, .value = 0.25 },
    };
    var queue = TestQueue{
        .interface = .{ .vtable = &TestQueue.vtable },
        .id = params.id_bias,
        .points = &points,
    };
    var changes = TestChanges{
        .interface = .{ .vtable = &TestChanges.vtable },
        .queue = &queue.interface,
    };
    var cursor = Component.ParameterChangesCursor.init(&changes.interface);
    cursor.applyAt(component, 32);
    try std.testing.expectEqual(@as(f64, 0.25), component.state.getNormalized(params.id_bias));
}

test "bus negotiation supports mono and stereo input" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.proc.vtable.base.release(@ptrCast(&component.proc));
    var mono = [_]u64{iface.SpeakerArr.kMono};
    var stereo = [_]u64{iface.SpeakerArr.kStereo};
    try std.testing.expectEqual(t.kResultOk, component.proc.vtable.setBusArrangements(
        &component.proc,
        &mono,
        1,
        &stereo,
        1,
    ));
    var arrangement: u64 = 0;
    try std.testing.expectEqual(t.kResultOk, component.proc.vtable.getBusArrangement(
        &component.proc,
        iface.BusDirections.kInput,
        0,
        &arrangement,
    ));
    try std.testing.expectEqual(iface.SpeakerArr.kMono, arrangement);
}

test "processing setup enforces the DSP contract" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.proc.vtable.base.release(@ptrCast(&component.proc));
    var setup: iface.ProcessSetup = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample64,
        .maxSamplesPerBlock = 512,
        .sampleRate = 48_000,
    };
    try std.testing.expectEqual(
        t.kInvalidArgument,
        component.proc.vtable.setupProcessing(&component.proc, &setup),
    );
    setup.symbolicSampleSize = iface.SymbolicSampleSizes.kSample32;
    setup.sampleRate = dsp.min_sample_rate - 1;
    try std.testing.expectEqual(
        t.kInvalidArgument,
        component.proc.vtable.setupProcessing(&component.proc, &setup),
    );
    setup.sampleRate = dsp.min_sample_rate;
    try std.testing.expectEqual(
        t.kResultOk,
        component.proc.vtable.setupProcessing(&component.proc, &setup),
    );
    try std.testing.expectEqual(
        dsp.tailSamples(dsp.min_sample_rate),
        component.proc.vtable.getTailSamples(&component.proc),
    );
}

test "bus methods reject invalid coordinates" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.comp.vtable.base.base.release(@ptrCast(&component.comp));
    try std.testing.expectEqual(
        @as(i32, 0),
        component.comp.vtable.getBusCount(&component.comp, iface.MediaTypes.kAudio, 99),
    );
    try std.testing.expectEqual(
        t.kInvalidArgument,
        component.comp.vtable.activateBus(
            &component.comp,
            iface.MediaTypes.kAudio,
            iface.BusDirections.kInput,
            1,
            1,
        ),
    );
}

test "automation past the block still reaches the state" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.comp.vtable.base.base.release(@ptrCast(&component.comp));
    const points = [_]TestPoint{.{ .offset = 64, .value = 0.9 }};
    var queue = TestQueue{
        .interface = .{ .vtable = &TestQueue.vtable },
        .id = params.id_bias,
        .points = &points,
    };
    var changes = TestChanges{
        .interface = .{ .vtable = &TestChanges.vtable },
        .queue = &queue.interface,
    };
    var cursor = Component.ParameterChangesCursor.init(&changes.interface);
    cursor.applyAt(component, 0);
    try std.testing.expect(cursor.nextOffset(0, 64) == null);
    try std.testing.expectEqual(params.defaults[2], component.state.getNormalized(params.id_bias));
    component.applyLastParameterChanges(&changes.interface);
    try std.testing.expectEqual(@as(f64, 0.9), component.state.getNormalized(params.id_bias));
}

test "blocks without usable input ring the tail out instead of truncating it" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.comp.vtable.base.base.release(@ptrCast(&component.comp));
    var setup: iface.ProcessSetup = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample32,
        .maxSamplesPerBlock = 256,
        .sampleRate = 48_000,
    };
    try std.testing.expectEqual(
        t.kResultOk,
        component.proc.vtable.setupProcessing(&component.proc, &setup),
    );

    var in_left: [256]f32 = @splat(0);
    var in_right: [256]f32 = @splat(0);
    in_left[0] = 1;
    in_right[0] = 1;
    var live_channels = [2]?[*]f32{ &in_left, &in_right };
    var dead_channels = [2]?[*]f32{ null, null };
    var out_left: [256]f32 = @splat(0);
    var out_right: [256]f32 = @splat(0);
    var out_channels = [2]?[*]f32{ &out_left, &out_right };
    var in_bus: iface.AudioBusBuffers = .{
        .numChannels = 2,
        .silenceFlags = 0,
        .buffers = .{ .channelBuffers32 = &live_channels },
    };
    var out_bus: iface.AudioBusBuffers = .{
        .numChannels = 2,
        .silenceFlags = 0,
        .buffers = .{ .channelBuffers32 = &out_channels },
    };
    var data: iface.ProcessData = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample32,
        .numSamples = 256,
        .numInputs = 1,
        .numOutputs = 1,
        .inputs = @ptrCast(&in_bus),
        .outputs = @ptrCast(&out_bus),
        .inputParameterChanges = null,
        .outputParameterChanges = null,
        .inputEvents = null,
        .outputEvents = null,
        .processContext = null,
    };
    try std.testing.expectEqual(
        t.kResultOk,
        component.proc.vtable.process(&component.proc, &data),
    );

    in_bus.buffers = .{ .channelBuffers32 = &dead_channels };
    try std.testing.expectEqual(
        t.kResultOk,
        component.proc.vtable.process(&component.proc, &data),
    );
    try std.testing.expectEqual(@as(u64, 0), out_bus.silenceFlags);

    @memset(&out_left, 99);
    @memset(&out_right, 99);
    data.numInputs = 0;
    data.inputs = null;
    try std.testing.expectEqual(
        t.kResultOk,
        component.proc.vtable.process(&component.proc, &data),
    );
    try std.testing.expectEqual(@as(u64, 0), out_bus.silenceFlags);
    for (out_left, out_right) |l, r| {
        try std.testing.expect(l != 99);
        try std.testing.expect(r != 99);
    }
}

test "an idle engine renders exact silence" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.comp.vtable.base.base.release(@ptrCast(&component.comp));
    var setup: iface.ProcessSetup = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample32,
        .maxSamplesPerBlock = 64,
        .sampleRate = 48_000,
    };
    try std.testing.expectEqual(
        t.kResultOk,
        component.proc.vtable.setupProcessing(&component.proc, &setup),
    );
    var left: [64]f32 = @splat(0.5);
    var right: [64]f32 = @splat(-0.5);
    var in_channels = [2]?[*]f32{ null, null };
    var out_channels = [2]?[*]f32{ &left, &right };
    var in_bus: iface.AudioBusBuffers = .{
        .numChannels = 2,
        .silenceFlags = 0,
        .buffers = .{ .channelBuffers32 = &in_channels },
    };
    var out_bus: iface.AudioBusBuffers = .{
        .numChannels = 2,
        .silenceFlags = 0,
        .buffers = .{ .channelBuffers32 = &out_channels },
    };
    var data: iface.ProcessData = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample32,
        .numSamples = 64,
        .numInputs = 1,
        .numOutputs = 1,
        .inputs = @ptrCast(&in_bus),
        .outputs = @ptrCast(&out_bus),
        .inputParameterChanges = null,
        .outputParameterChanges = null,
        .inputEvents = null,
        .outputEvents = null,
        .processContext = null,
    };
    try std.testing.expectEqual(
        t.kResultOk,
        component.proc.vtable.process(&component.proc, &data),
    );
    try std.testing.expectEqual(@as(u64, 3), out_bus.silenceFlags);
    for (left, right) |l, r| {
        try std.testing.expectEqual(@as(f32, 0), l);
        try std.testing.expectEqual(@as(f32, 0), r);
    }
}

test "typed parameter strings convert back to normalized values" {
    const component = try Component.create(std.testing.allocator);
    defer _ = component.ctrl.vtable.base.base.release(@ptrCast(&component.ctrl));
    const controller = &component.ctrl;
    const Case = struct { id: u32, text: []const u8, normalized: f64 };
    const cases = [_]Case{
        .{ .id = params.id_bypass, .text = "On", .normalized = 1 },
        .{ .id = params.id_drive, .text = "12.0", .normalized = 0.4 },
        .{ .id = params.id_bias, .text = "50", .normalized = 0.5 },
        .{ .id = params.id_width, .text = "150", .normalized = 0.75 },
        .{ .id = params.id_mix, .text = "25", .normalized = 0.25 },
        .{ .id = params.id_output, .text = "-6.0", .normalized = 0.5 },
        .{ .id = params.id_mode, .text = "Hard", .normalized = 1 },
        // Hosts that do not know the names fall back to the step index.
        .{ .id = params.id_mode, .text = "0", .normalized = 0 },
    };
    var text: [128]u16 = undefined;
    var value: f64 = 0;
    for (cases) |case| {
        text = @splat(0);
        for (case.text, 0..) |ch, i| text[i] = ch;
        try std.testing.expectEqual(t.kResultOk, controller.vtable.getParamValueByString(
            controller,
            case.id,
            &text,
            &value,
        ));
        try std.testing.expectApproxEqAbs(case.normalized, value, 1e-12);
    }

    text = @splat(0);
    for ("junk", 0..) |ch, i| text[i] = ch;
    try std.testing.expectEqual(t.kResultFalse, controller.vtable.getParamValueByString(
        controller,
        params.id_drive,
        &text,
        &value,
    ));
    text = @splat('1');
    try std.testing.expectEqual(t.kResultFalse, controller.vtable.getParamValueByString(
        controller,
        params.id_drive,
        &text,
        &value,
    ));
    text = @splat(0);
    try std.testing.expectEqual(t.kInvalidArgument, controller.vtable.getParamValueByString(
        controller,
        99,
        &text,
        &value,
    ));
}

test "silence flags describe rendered channels" {
    const silent = [_]f32{ 0, -0.0, 0 };
    const signal = [_]f32{ 0, 0.25, 0 };
    try std.testing.expectEqual(@as(u64, 3), Component.outputSilenceFlags(&silent, &silent, 2));
    try std.testing.expectEqual(@as(u64, 2), Component.outputSilenceFlags(&signal, &silent, 2));
    try std.testing.expectEqual(@as(u64, 0), Component.outputSilenceFlags(&signal, &signal, 2));
}
