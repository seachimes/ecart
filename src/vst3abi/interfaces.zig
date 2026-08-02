//! VST3 vtable definitions. Layouts, IIDs, and method order are transcribed
//! from and checked against Steinberg's vst3_c_api.h.
//! Portions derived from that header are Copyright (c) 2025,
//! Steinberg Media Technologies GmbH and used under the BSD-3-Clause license.
//! See THIRD_PARTY_NOTICES.md for the complete license terms.
const std = @import("std");
const t = @import("types.zig");

pub const TUID = t.TUID;
const tresult = t.tresult;
const TBool = t.TBool;

// ---- Constants ----
pub const MediaTypes = struct {
    pub const kAudio: i32 = 0;
    pub const kEvent: i32 = 1;
};
pub const BusDirections = struct {
    pub const kInput: i32 = 0;
    pub const kOutput: i32 = 1;
};
pub const BusTypes = struct {
    pub const kMain: i32 = 0;
    pub const kAux: i32 = 1;
};
pub const BusFlags = struct {
    pub const kDefaultActive: u32 = 1;
};
pub const IoModes = struct {
    pub const kSimple: i32 = 0;
    pub const kAdvanced: i32 = 1;
    pub const kOfflineProcessing: i32 = 2;
};
pub const ProcessModes = struct {
    pub const kRealtime: i32 = 0;
    pub const kPrefetch: i32 = 1;
    pub const kOffline: i32 = 2;
};
pub const SymbolicSampleSizes = struct {
    pub const kSample32: i32 = 0;
    pub const kSample64: i32 = 1;
};
pub const SpeakerArr = struct {
    pub const kMono: u64 = 1 << 19;
    pub const kStereo: u64 = 3; // kSpeakerL | kSpeakerR
};
pub const ParameterFlags = struct {
    pub const kCanAutomate: i32 = 1 << 0;
    pub const kIsReadOnly: i32 = 1 << 1;
    pub const kIsWrapAround: i32 = 1 << 2;
    pub const kIsList: i32 = 1 << 3;
    pub const kIsHidden: i32 = 1 << 4;
    pub const kIsProgramChange: i32 = 1 << 15;
    pub const kIsBypass: i32 = 1 << 16;
};
pub const ProcessContextStates = struct {
    pub const kPlaying: u32 = 1 << 1;
    pub const kProjectTimeMusicValid: u32 = 1 << 9;
    pub const kTempoValid: u32 = 1 << 10;
};
pub const ContextRequirements = struct {
    pub const kNeedProjectTimeMusic: u32 = 1 << 2;
    pub const kNeedTempo: u32 = 1 << 6;
    pub const kNeedTransportState: u32 = 1 << 10;
};
pub const kManyInstances: i32 = 0x7FFFFFFF;
pub const FactoryFlags = struct {
    pub const kUnicode: i32 = 1 << 4;
};

// ---- Data types ----
pub const PFactoryInfo = extern struct {
    vendor: [64]u8,
    url: [256]u8,
    email: [128]u8,
    flags: i32,
};
pub const PClassInfo = extern struct {
    cid: TUID,
    cardinality: i32,
    category: [32]u8,
    name: [64]u8,
};
pub const PClassInfo2 = extern struct {
    cid: TUID,
    cardinality: i32,
    category: [32]u8,
    name: [64]u8,
    classFlags: u32,
    subCategories: [128]u8,
    vendor: [64]u8,
    version: [64]u8,
    sdkVersion: [64]u8,
};
pub const BusInfo = extern struct {
    mediaType: i32,
    direction: i32,
    channelCount: i32,
    name: t.String128,
    busType: i32,
    flags: u32,
};
pub const RoutingInfo = extern struct {
    mediaType: i32,
    busIndex: i32,
    channel: i32,
};
pub const ProcessSetup = extern struct {
    processMode: i32,
    symbolicSampleSize: i32,
    maxSamplesPerBlock: i32,
    sampleRate: f64,
};
pub const AudioBusBuffers = extern struct {
    numChannels: i32,
    silenceFlags: u64,
    buffers: extern union {
        channelBuffers32: ?[*]?[*]f32,
        channelBuffers64: ?[*]?[*]f64,
    },
};
pub const FrameRate = extern struct {
    framesPerSecond: u32,
    flags: u32,
};
pub const Chord = extern struct {
    keyNote: u8,
    rootNote: u8,
    chordMask: i16,
};
pub const ProcessContext = extern struct {
    state: u32,
    sampleRate: f64,
    projectTimeSamples: i64,
    systemTime: i64,
    continousTimeSamples: i64,
    projectTimeMusic: f64,
    barPositionMusic: f64,
    cycleStartMusic: f64,
    cycleEndMusic: f64,
    tempo: f64,
    timeSigNumerator: i32,
    timeSigDenominator: i32,
    chord: Chord,
    smpteOffsetSubframes: i32,
    frameRate: FrameRate,
    samplesToNextClock: i32,
};
pub const ProcessData = extern struct {
    processMode: i32,
    symbolicSampleSize: i32,
    numSamples: i32,
    numInputs: i32,
    numOutputs: i32,
    inputs: ?[*]AudioBusBuffers,
    outputs: ?[*]AudioBusBuffers,
    inputParameterChanges: ?*IParameterChanges,
    outputParameterChanges: ?*IParameterChanges,
    inputEvents: ?*anyopaque,
    outputEvents: ?*anyopaque,
    processContext: ?*ProcessContext,
};
pub const ParameterInfo = extern struct {
    id: u32,
    title: t.String128,
    shortTitle: t.String128,
    units: t.String128,
    stepCount: i32,
    defaultNormalizedValue: f64,
    unitId: i32,
    flags: i32,
};

// ---- Interfaces ----
pub const FUnknown = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0x00000000, 0x00000000, 0xC0000000, 0x00000046);
    pub const VTable = extern struct {
        queryInterface: *const fn (*FUnknown, *const TUID, *?*anyopaque) callconv(.c) tresult,
        addRef: *const fn (*FUnknown) callconv(.c) u32,
        release: *const fn (*FUnknown) callconv(.c) u32,
    };
};

pub const IPluginBase = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0x22888DDB, 0x156E45AE, 0x8358B348, 0x08190625);
    pub const VTable = extern struct {
        base: FUnknown.VTable,
        initialize: *const fn (*IPluginBase, ?*FUnknown) callconv(.c) tresult,
        terminate: *const fn (*IPluginBase) callconv(.c) tresult,
    };
};

pub const IPluginFactory = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0x7A4D811C, 0x52114A1F, 0xAED9D2EE, 0x0B43BF9F);
    pub const VTable = extern struct {
        base: FUnknown.VTable,
        getFactoryInfo: *const fn (*IPluginFactory, *PFactoryInfo) callconv(.c) tresult,
        countClasses: *const fn (*IPluginFactory) callconv(.c) i32,
        getClassInfo: *const fn (*IPluginFactory, i32, *PClassInfo) callconv(.c) tresult,
        createInstance: *const fn (*IPluginFactory, ?[*]const u8, ?[*]const u8, *?*anyopaque) callconv(.c) tresult,
    };
};

pub const IPluginFactory2 = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0x0007B650, 0xF24B4C0B, 0xA464EDB9, 0xF00B2ABB);
    pub const VTable = extern struct {
        base: IPluginFactory.VTable,
        getClassInfo2: *const fn (*IPluginFactory2, i32, *PClassInfo2) callconv(.c) tresult,
    };
};

pub const IBStream = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0xC3BF6EA2, 0x30994752, 0x9B6BF990, 0x1EE33E9B);
    pub const VTable = extern struct {
        base: FUnknown.VTable,
        read: *const fn (*IBStream, ?*anyopaque, i32, ?*i32) callconv(.c) tresult,
        write: *const fn (*IBStream, ?*anyopaque, i32, ?*i32) callconv(.c) tresult,
        seek: *const fn (*IBStream, i64, i32, ?*i64) callconv(.c) tresult,
        tell: *const fn (*IBStream, ?*i64) callconv(.c) tresult,
    };
};

pub const IComponent = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0xE831FF31, 0xF2D54301, 0x928EBBEE, 0x25697802);
    pub const VTable = extern struct {
        base: IPluginBase.VTable,
        getControllerClassId: *const fn (*IComponent, *TUID) callconv(.c) tresult,
        setIoMode: *const fn (*IComponent, i32) callconv(.c) tresult,
        getBusCount: *const fn (*IComponent, i32, i32) callconv(.c) i32,
        getBusInfo: *const fn (*IComponent, i32, i32, i32, *BusInfo) callconv(.c) tresult,
        getRoutingInfo: *const fn (*IComponent, *RoutingInfo, *RoutingInfo) callconv(.c) tresult,
        activateBus: *const fn (*IComponent, i32, i32, i32, TBool) callconv(.c) tresult,
        setActive: *const fn (*IComponent, TBool) callconv(.c) tresult,
        setState: *const fn (*IComponent, ?*IBStream) callconv(.c) tresult,
        getState: *const fn (*IComponent, ?*IBStream) callconv(.c) tresult,
    };
};

pub const IAudioProcessor = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0x42043F99, 0xB7DA453C, 0xA569E79D, 0x9AAEC33D);
    pub const VTable = extern struct {
        base: FUnknown.VTable,
        setBusArrangements: *const fn (*IAudioProcessor, ?[*]u64, i32, ?[*]u64, i32) callconv(.c) tresult,
        getBusArrangement: *const fn (*IAudioProcessor, i32, i32, *u64) callconv(.c) tresult,
        canProcessSampleSize: *const fn (*IAudioProcessor, i32) callconv(.c) tresult,
        getLatencySamples: *const fn (*IAudioProcessor) callconv(.c) u32,
        setupProcessing: *const fn (*IAudioProcessor, *ProcessSetup) callconv(.c) tresult,
        setProcessing: *const fn (*IAudioProcessor, TBool) callconv(.c) tresult,
        process: *const fn (*IAudioProcessor, *ProcessData) callconv(.c) tresult,
        getTailSamples: *const fn (*IAudioProcessor) callconv(.c) u32,
    };
};

pub const IEditController = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0xDCD7BBE3, 0x7742448D, 0xA874AACC, 0x979C759E);
    pub const VTable = extern struct {
        base: IPluginBase.VTable,
        setComponentState: *const fn (*IEditController, ?*IBStream) callconv(.c) tresult,
        setState: *const fn (*IEditController, ?*IBStream) callconv(.c) tresult,
        getState: *const fn (*IEditController, ?*IBStream) callconv(.c) tresult,
        getParameterCount: *const fn (*IEditController) callconv(.c) i32,
        getParameterInfo: *const fn (*IEditController, i32, *ParameterInfo) callconv(.c) tresult,
        getParamStringByValue: *const fn (*IEditController, u32, f64, *t.String128) callconv(.c) tresult,
        getParamValueByString: *const fn (*IEditController, u32, ?[*]u16, *f64) callconv(.c) tresult,
        normalizedParamToPlain: *const fn (*IEditController, u32, f64) callconv(.c) f64,
        plainParamToNormalized: *const fn (*IEditController, u32, f64) callconv(.c) f64,
        getParamNormalized: *const fn (*IEditController, u32) callconv(.c) f64,
        setParamNormalized: *const fn (*IEditController, u32, f64) callconv(.c) tresult,
        setComponentHandler: *const fn (*IEditController, ?*FUnknown) callconv(.c) tresult,
        createView: *const fn (*IEditController, ?[*]const u8) callconv(.c) ?*anyopaque,
    };
};

pub const IProcessContextRequirements = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0x2A654303, 0xEF764E3D, 0x95B5FE83, 0x730EF6D0);
    pub const VTable = extern struct {
        base: FUnknown.VTable,
        getProcessContextRequirements: *const fn (*IProcessContextRequirements) callconv(.c) u32,
    };
};

pub const IParamValueQueue = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0x01263A18, 0xED074F6F, 0x98C9D356, 0x4686F9BA);
    pub const VTable = extern struct {
        base: FUnknown.VTable,
        getParameterId: *const fn (*IParamValueQueue) callconv(.c) u32,
        getPointCount: *const fn (*IParamValueQueue) callconv(.c) i32,
        getPoint: *const fn (*IParamValueQueue, i32, *i32, *f64) callconv(.c) tresult,
        addPoint: *const fn (*IParamValueQueue, i32, f64, *i32) callconv(.c) tresult,
    };
};

pub const IParameterChanges = extern struct {
    vtable: *const VTable,
    pub const iid = t.uid(0xA4779663, 0x0BB64A56, 0xB44384A8, 0x466FEB9D);
    pub const VTable = extern struct {
        base: FUnknown.VTable,
        getParameterCount: *const fn (*IParameterChanges) callconv(.c) i32,
        getParameterData: *const fn (*IParameterChanges, i32) callconv(.c) ?*IParamValueQueue,
        addParameterData: *const fn (*IParameterChanges, *const u32, *i32) callconv(.c) ?*IParamValueQueue,
    };
};

test "struct layouts match VST3 C ABI" {
    try std.testing.expectEqual(72, @offsetOf(ProcessContext, "tempo"));
    try std.testing.expectEqual(112, @sizeOf(ProcessContext));
    try std.testing.expectEqual(24, @sizeOf(AudioBusBuffers));
    try std.testing.expectEqual(72, @offsetOf(ProcessData, "processContext"));
    try std.testing.expectEqual(80, @sizeOf(ProcessData));
    try std.testing.expectEqual(792, @sizeOf(ParameterInfo));
    try std.testing.expectEqual(776, @offsetOf(ParameterInfo, "defaultNormalizedValue"));
}
