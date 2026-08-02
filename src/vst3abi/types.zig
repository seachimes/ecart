//! VST3 base types and constants, transcribed from Steinberg's vst3_c_api.h.
//! Portions derived from that header are Copyright (c) 2025,
//! Steinberg Media Technologies GmbH and used under the BSD-3-Clause license.
//! See THIRD_PARTY_NOTICES.md for the complete license terms.
//! No SDK code is linked or executed.
const std = @import("std");
const builtin = @import("builtin");

pub const TUID = [16]u8;
pub const tresult = i32;
pub const TBool = u8;
pub const ParamValue = f64;
pub const ParamID = u32;
pub const String128 = [128]u16;
pub const SpeakerArrangement = u64;

const com_compatible = builtin.os.tag == .windows;

/// SMTG_INLINE_UID: COM-compatible byte order on Windows (l1 LE, l2 halves
/// swapped), plain big-endian elsewhere.
pub fn uid(comptime l1: u32, comptime l2: u32, comptime l3: u32, comptime l4: u32) TUID {
    if (com_compatible) {
        return .{
            @truncate(l1),       @truncate(l1 >> 8),  @truncate(l1 >> 16), @truncate(l1 >> 24),
            @truncate(l2 >> 16), @truncate(l2 >> 24), @truncate(l2),       @truncate(l2 >> 8),
            @truncate(l3 >> 24), @truncate(l3 >> 16), @truncate(l3 >> 8),  @truncate(l3),
            @truncate(l4 >> 24), @truncate(l4 >> 16), @truncate(l4 >> 8),  @truncate(l4),
        };
    }
    return .{
        @truncate(l1 >> 24), @truncate(l1 >> 16), @truncate(l1 >> 8), @truncate(l1),
        @truncate(l2 >> 24), @truncate(l2 >> 16), @truncate(l2 >> 8), @truncate(l2),
        @truncate(l3 >> 24), @truncate(l3 >> 16), @truncate(l3 >> 8), @truncate(l3),
        @truncate(l4 >> 24), @truncate(l4 >> 16), @truncate(l4 >> 8), @truncate(l4),
    };
}

pub const kResultOk: tresult = 0;
pub const kResultTrue: tresult = 0;
pub const kResultFalse: tresult = 1;
pub const kNoInterface: tresult = if (com_compatible) @bitCast(@as(u32, 0x80004002)) else -1;
pub const kInvalidArgument: tresult = if (com_compatible) @bitCast(@as(u32, 0x80070057)) else 2;
pub const kNotImplemented: tresult = if (com_compatible) @bitCast(@as(u32, 0x80004001)) else 3;
pub const kInternalError: tresult = if (com_compatible) @bitCast(@as(u32, 0x80004005)) else 4;
pub const kNotInitialized: tresult = if (com_compatible) @bitCast(@as(u32, 0x8000FFFF)) else 5;
pub const kOutOfMemory: tresult = if (com_compatible) @bitCast(@as(u32, 0x8007000E)) else 6;

pub fn iidEql(a: *const TUID, b: *const TUID) bool {
    return std.mem.eql(u8, a, b);
}

test "uid byte order (non-COM / big-endian per u32)" {
    const id = uid(0x00000000, 0x00000000, 0xC0000000, 0x00000046);
    if (@import("builtin").os.tag != .windows) {
        try std.testing.expectEqual(@as(u8, 0x00), id[0]);
        try std.testing.expectEqual(@as(u8, 0xC0), id[8]);
        try std.testing.expectEqual(@as(u8, 0x46), id[15]);
    }
}
