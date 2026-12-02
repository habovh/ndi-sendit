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

// NDIlib_recv_bandwidth_e: receive audio only (no video decode/transfer).
let NDIlib_recv_bandwidth_audio_only: Int32 = 10
let NDIlib_recv_bandwidth_highest: Int32 = 100
// NDIlib_recv_color_format_e: irrelevant for audio-only receivers.
let NDIlib_recv_color_format_fastest: Int32 = 100

// NDIlib_frame_type_e, as returned by NDIlib_recv_capture_v3.
let NDIlib_frame_type_none: Int32 = 0
let NDIlib_frame_type_video: Int32 = 1
let NDIlib_frame_type_audio: Int32 = 2
let NDIlib_frame_type_metadata: Int32 = 3
let NDIlib_frame_type_error: Int32 = 4
let NDIlib_frame_type_status_change: Int32 = 100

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

/// Mirrors `NDIlib_source_t`. The second field is a union of
/// `p_url_address` / `p_ip_address` in the SDK; both are `const char*`.
struct NDIlib_source_t {
    var p_ndi_name: UnsafePointer<CChar>?
    var p_url_address: UnsafePointer<CChar>?
}

/// Mirrors `NDIlib_find_create_t`.
struct NDIlib_find_create_t {
    var show_local_sources: Bool
    var p_groups: UnsafePointer<CChar>?
    var p_extra_ips: UnsafePointer<CChar>?
}

/// Mirrors `NDIlib_recv_create_v3_t`. Both enums are 32-bit in the SDK.
struct NDIlib_recv_create_v3_t {
    var source_to_connect_to: NDIlib_source_t
    var color_format: Int32
    var bandwidth: Int32
    var allow_video_fields: Bool
    var p_ndi_recv_name: UnsafePointer<CChar>?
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

typealias NDIlib_find_create_v2_func          = @convention(c) (UnsafeRawPointer?) -> OpaquePointer?
typealias NDIlib_find_destroy_func            = @convention(c) (OpaquePointer?) -> Void
typealias NDIlib_find_wait_for_sources_func   = @convention(c) (OpaquePointer?, UInt32) -> Bool
// Returns `const NDIlib_source_t*`, valid until the next call on the finder.
typealias NDIlib_find_get_current_sources_func = @convention(c) (OpaquePointer?, UnsafeMutablePointer<UInt32>?) -> UnsafeRawPointer?

typealias NDIlib_recv_create_v3_func          = @convention(c) (UnsafeRawPointer?) -> OpaquePointer?
typealias NDIlib_recv_destroy_func            = @convention(c) (OpaquePointer?) -> Void
// (instance, video*, audio*, metadata*, timeout_ms) -> NDIlib_frame_type_e
typealias NDIlib_recv_capture_v3_func         = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UInt32) -> Int32
typealias NDIlib_recv_free_audio_v3_func      = @convention(c) (OpaquePointer?, UnsafeRawPointer?) -> Void
typealias NDIlib_recv_free_metadata_func      = @convention(c) (OpaquePointer?, UnsafeRawPointer?) -> Void
typealias NDIlib_recv_get_no_connections_func = @convention(c) (OpaquePointer?) -> Int32
