// NDITypes.swift
// Swift-side mirrors of a small subset of the NDI SDK C API.
// We only declare the types/fields we actually use; this keeps the
// Swift layer slim and avoids pulling in a bridging header.
//
// Reference: <Processing.NDI.Lib.h> from the NDI SDK for Apple.

import Foundation

// MARK: - FourCC helpers

@inline(__always)
func NDI_FOURCC(_ a: Character, _ b: Character, _ c: Character, _ d: Character) -> UInt32 {
    let aa = UInt32(a.asciiValue ?? 0)
    let bb = UInt32(b.asciiValue ?? 0)
    let cc = UInt32(c.asciiValue ?? 0)
    let dd = UInt32(d.asciiValue ?? 0)
    return aa | (bb << 8) | (cc << 16) | (dd << 24)
}

// Audio FourCC (planar Float32, preferred for NDI 5+)
let NDIlib_FourCC_audio_type_FLTP: UInt32 = NDI_FOURCC("F", "L", "T", "p")

// MARK: - Constants

// Sentinel asking the SDK to synthesize a monotonic timecode
let NDIlib_send_timecode_synthesize: Int64 = Int64.max

// MARK: - C structs (Swift-layout matched)

/// Mirrors `NDIlib_send_create_t`.
/// We allocate the C string ourselves via strdup and free it in `cleanup()`.
struct NDIlib_send_create_t {
    var p_ndi_name: UnsafePointer<CChar>?
    var p_groups: UnsafePointer<CChar>?
    var clock_video: Bool
    var clock_audio: Bool

    /// Audio-only senders never clock video (nothing to clock), and live
    /// microphone capture is already real-time paced, so audio clocking
    /// would only add latency.
    init(name: String, groups: String? = nil, clockVideo: Bool = false, clockAudio: Bool = false) {
        self.p_ndi_name = UnsafePointer(strdup(name))
        self.p_groups = groups.map { UnsafePointer(strdup($0)) } ?? nil
        self.clock_video = clockVideo
        self.clock_audio = clockAudio
    }

    mutating func cleanup() {
        if let p = p_ndi_name { free(UnsafeMutableRawPointer(mutating: p)) }
        if let p = p_groups { free(UnsafeMutableRawPointer(mutating: p)) }
        p_ndi_name = nil
        p_groups = nil
    }
}

/// Mirrors `NDIlib_audio_frame_v3_t`.
/// For planar float audio (FLTP), `channel_stride_in_bytes` applies.
struct NDIlib_audio_frame_v3_t {
    var sample_rate: Int32
    var no_channels: Int32
    var no_samples: Int32
    var timecode: Int64
    var FourCC: UInt32
    var p_data: UnsafeMutableRawPointer?
    var channel_stride_in_bytes: Int32
    var p_metadata: UnsafePointer<CChar>?
    var timestamp: Int64

    init(sampleRate: Int32,
         channels: Int32,
         samples: Int32,
         data: UnsafeMutableRawPointer?,
         channelStrideBytes: Int32,
         fourCC: UInt32 = NDIlib_FourCC_audio_type_FLTP) {
        self.sample_rate = sampleRate
        self.no_channels = channels
        self.no_samples = samples
        self.timecode = NDIlib_send_timecode_synthesize
        self.FourCC = fourCC
        self.p_data = data
        self.channel_stride_in_bytes = channelStrideBytes
        self.p_metadata = nil
        self.timestamp = NDIlib_send_timecode_synthesize
    }
}

/// Mirrors `NDIlib_metadata_frame_t`. `length` 0 means "NUL-terminated";
/// Swift's natural layout (Int32, 4 bytes padding, Int64, pointer) matches C.
struct NDIlib_metadata_frame_t {
    var length: Int32
    var timecode: Int64
    var p_data: UnsafeMutablePointer<CChar>?

    init(data: UnsafeMutablePointer<CChar>?) {
        self.length = 0
        self.timecode = NDIlib_send_timecode_synthesize
        self.p_data = data
    }
}

// MARK: - Function-pointer typealiases

typealias NDIlib_initialize_func              = @convention(c) () -> Bool
typealias NDIlib_destroy_func                 = @convention(c) () -> Void
typealias NDIlib_version_func                 = @convention(c) () -> UnsafePointer<CChar>?
typealias NDIlib_is_supported_CPU_func        = @convention(c) () -> Bool

typealias NDIlib_send_create_func             = @convention(c) (UnsafeRawPointer?) -> OpaquePointer?
typealias NDIlib_send_destroy_func            = @convention(c) (OpaquePointer?) -> Void
typealias NDIlib_send_send_audio_v3_func      = @convention(c) (OpaquePointer?, UnsafeRawPointer?) -> Void
typealias NDIlib_send_get_no_connections_func = @convention(c) (OpaquePointer?, UInt32) -> Int32
typealias NDIlib_send_send_metadata_func      = @convention(c) (OpaquePointer?, UnsafeRawPointer?) -> Void
typealias NDIlib_send_add_connection_metadata_func   = @convention(c) (OpaquePointer?, UnsafeRawPointer?) -> Void
typealias NDIlib_send_clear_connection_metadata_func = @convention(c) (OpaquePointer?) -> Void
