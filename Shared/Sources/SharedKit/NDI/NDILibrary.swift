// NDILibrary.swift
// Runtime loader for the NDI SDK's libndi.dylib.
//
// Why dlopen instead of a bridging header?
//   - The NDI SDK ships only dynamic libraries (no static linking allowed per
//     the license).
//   - Loading dynamically keeps the Xcode project free of an Objective-C
//     bridging header and lets the apps build and launch on machines that
//     haven't installed the NDI SDK (it surfaces a proper error instead of
//     failing at load time).
//
// Release builds bundle the runtime in Contents/Frameworks (see
// scripts/embed-ndi-runtime.sh), which is always tried first. The system
// install paths are a fallback for dev builds made without the SDK.

import Foundation

// Loading/unloading is main-actor orchestrated. Sender create/destroy uses its
// dedicated lifecycle queue, and immutable resolved send functions are called
// on capture queues. Shutdown awaits sender destruction before mutation or
// dlclose, providing the external synchronization for this type.
public final class NDILibrary: @unchecked Sendable {
    public static let shared = NDILibrary()

    public enum LoadError: Error, LocalizedError {
        case libraryMissing
        case unsupportedCPU
        case initializeFailed
        case symbolMissing(String)

        public var errorDescription: String? {
            switch self {
            case .libraryMissing:
                return "NDI runtime not found. Reinstall the app, or install the NDI SDK from ndi.video/sdk, then check again."
            case .unsupportedCPU:
                return "This CPU is not supported by the NDI runtime."
            case .initializeFailed:
                return "NDIlib_initialize() returned false."
            case .symbolMissing(let name):
                return "NDI symbol missing: \(name). Try reinstalling the NDI SDK."
            }
        }
    }

    // MARK: State

    public private(set) var isLoaded = false
    /// True when the runtime in use is the copy bundled inside the app.
    public private(set) var isBundledRuntime = false
    private var handle: UnsafeMutableRawPointer?

    // Function pointers we actually call.
    fileprivate var _initialize: NDIlib_initialize_func?
    fileprivate var _destroy: NDIlib_destroy_func?
    fileprivate var _version: NDIlib_version_func?
    fileprivate var _isSupportedCPU: NDIlib_is_supported_CPU_func?
    fileprivate var _sendCreate: NDIlib_send_create_func?
    fileprivate var _sendDestroy: NDIlib_send_destroy_func?
    fileprivate var _sendAudioV3: NDIlib_send_send_audio_v3_func?
    fileprivate var _sendGetNoConnections: NDIlib_send_get_no_connections_func?
    fileprivate var _sendMetadata: NDIlib_send_send_metadata_func?
    fileprivate var _sendAddConnectionMetadata: NDIlib_send_add_connection_metadata_func?
    fileprivate var _sendClearConnectionMetadata: NDIlib_send_clear_connection_metadata_func?
    fileprivate var _findCreateV2: NDIlib_find_create_v2_func?
    fileprivate var _findDestroy: NDIlib_find_destroy_func?
    fileprivate var _findWaitForSources: NDIlib_find_wait_for_sources_func?
    fileprivate var _findGetCurrentSources: NDIlib_find_get_current_sources_func?
    fileprivate var _recvCreateV3: NDIlib_recv_create_v3_func?
    fileprivate var _recvDestroy: NDIlib_recv_destroy_func?
    fileprivate var _recvCaptureV3: NDIlib_recv_capture_v3_func?
    fileprivate var _recvFreeAudioV3: NDIlib_recv_free_audio_v3_func?
    fileprivate var _recvFreeMetadata: NDIlib_recv_free_metadata_func?
    fileprivate var _recvGetNoConnections: NDIlib_recv_get_no_connections_func?

    // MARK: Path discovery

    /// The runtime bundled in Contents/Frameworks, when the build embedded one.
    static var bundledPath: String? {
        Bundle.main.privateFrameworksURL?.appendingPathComponent("libndi.dylib").path
    }

    private static let systemPaths: [String] = [
        "/Library/NDI SDK for Apple/lib/macOS/libndi.dylib",
        "/Library/NDI Advanced SDK for Apple/lib/macOS/libndi_advanced.dylib",
        "/Library/NDI Advanced SDK for Apple/lib/macOS/libndi.dylib",
        "/usr/local/lib/libndi.dylib",
        "/opt/homebrew/lib/libndi.dylib",
    ]

    private init() {}

    // MARK: Load / unload

    /// Loads libndi.dylib and resolves the function pointers we need.
    /// Safe to call more than once; subsequent calls are no-ops.
    public func load() throws {
        if isLoaded { return }

        let bundled = Self.bundledPath
        for path in [bundled].compactMap({ $0 }) + Self.systemPaths {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                handle = h
                isBundledRuntime = path == bundled
                sharedKitLog("NDI library loaded from \(path)")
                break
            }
            let reason = dlerror().map { String(cString: $0) } ?? "unknown error"
            sharedKitLog("NDI library at \(path) failed to load: \(reason)")
        }

        guard let h = handle else {
            throw LoadError.libraryMissing
        }

        try resolveSymbols(h)

        if let check = _isSupportedCPU, !check() {
            throw LoadError.unsupportedCPU
        }

        guard let initFn = _initialize, initFn() else {
            throw LoadError.initializeFailed
        }

        isLoaded = true
        if let v = version() {
            sharedKitLog("\(v)")
        }
    }

    public func unload() {
        if isLoaded {
            _destroy?()
        }
        isLoaded = false
        isBundledRuntime = false
        clearSymbols()
        if let h = handle {
            dlclose(h)
        }
        handle = nil
    }

    deinit { unload() }

    // MARK: Convenience accessors

    public func version() -> String? {
        guard let v = _version?() else { return nil }
        return String(cString: v)
    }

    /// The dotted version number in `version()`, e.g. "6.4.0.2".
    public var runtimeVersion: String? {
        version()?
            .split(separator: " ")
            .last { $0.first?.isNumber == true && $0.contains(".") }
            .map(String.init)
    }

    // MARK: Symbol resolution

    private func resolveSymbols(_ h: UnsafeMutableRawPointer) throws {
        func sym<T>(_ name: String, as type: T.Type) throws -> T {
            guard let raw = dlsym(h, name) else {
                throw LoadError.symbolMissing(name)
            }
            return unsafeBitCast(raw, to: type)
        }

        _initialize           = try sym("NDIlib_initialize",               as: NDIlib_initialize_func.self)
        _destroy              = try sym("NDIlib_destroy",                  as: NDIlib_destroy_func.self)
        _version              = try sym("NDIlib_version",                  as: NDIlib_version_func.self)
        _isSupportedCPU       = try? sym("NDIlib_is_supported_CPU",        as: NDIlib_is_supported_CPU_func.self)
        _sendCreate           = try sym("NDIlib_send_create",              as: NDIlib_send_create_func.self)
        _sendDestroy          = try sym("NDIlib_send_destroy",             as: NDIlib_send_destroy_func.self)
        _sendAudioV3          = try sym("NDIlib_send_send_audio_v3",       as: NDIlib_send_send_audio_v3_func.self)
        _sendGetNoConnections = try sym("NDIlib_send_get_no_connections",  as: NDIlib_send_get_no_connections_func.self)
        // Metadata is informational; a runtime without it still streams.
        _sendMetadata                = try? sym("NDIlib_send_send_metadata",              as: NDIlib_send_send_metadata_func.self)
        _sendAddConnectionMetadata   = try? sym("NDIlib_send_add_connection_metadata",    as: NDIlib_send_add_connection_metadata_func.self)
        _sendClearConnectionMetadata = try? sym("NDIlib_send_clear_connection_metadata",  as: NDIlib_send_clear_connection_metadata_func.self)
        // Finding and receiving are optional so a runtime lacking them can
        // never stop a sender-only app from loading; see `supportsReceiving`.
        _findCreateV2          = try? sym("NDIlib_find_create_v2",            as: NDIlib_find_create_v2_func.self)
        _findDestroy           = try? sym("NDIlib_find_destroy",              as: NDIlib_find_destroy_func.self)
        _findWaitForSources    = try? sym("NDIlib_find_wait_for_sources",     as: NDIlib_find_wait_for_sources_func.self)
        _findGetCurrentSources = try? sym("NDIlib_find_get_current_sources",  as: NDIlib_find_get_current_sources_func.self)
        _recvCreateV3          = try? sym("NDIlib_recv_create_v3",            as: NDIlib_recv_create_v3_func.self)
        _recvDestroy           = try? sym("NDIlib_recv_destroy",              as: NDIlib_recv_destroy_func.self)
        _recvCaptureV3         = try? sym("NDIlib_recv_capture_v3",           as: NDIlib_recv_capture_v3_func.self)
        _recvFreeAudioV3       = try? sym("NDIlib_recv_free_audio_v3",        as: NDIlib_recv_free_audio_v3_func.self)
        _recvFreeMetadata      = try? sym("NDIlib_recv_free_metadata",        as: NDIlib_recv_free_metadata_func.self)
        _recvGetNoConnections  = try? sym("NDIlib_recv_get_no_connections",   as: NDIlib_recv_get_no_connections_func.self)
    }

    private func clearSymbols() {
        _initialize = nil
        _destroy = nil
        _version = nil
        _isSupportedCPU = nil
        _sendCreate = nil
        _sendDestroy = nil
        _sendAudioV3 = nil
        _sendGetNoConnections = nil
        _sendMetadata = nil
        _sendAddConnectionMetadata = nil
        _sendClearConnectionMetadata = nil
        _findCreateV2 = nil
        _findDestroy = nil
        _findWaitForSources = nil
        _findGetCurrentSources = nil
        _recvCreateV3 = nil
        _recvDestroy = nil
        _recvCaptureV3 = nil
        _recvFreeAudioV3 = nil
        _recvFreeMetadata = nil
        _recvGetNoConnections = nil
    }
}

// MARK: - Low-level send wrappers
//
// Everything below takes an `OpaquePointer` sender instance and forwards
// through the resolved function pointers. Kept small on purpose; the
// higher-level lifecycle lives in NDISender.swift.

extension NDILibrary {

    func createSender(name: String, groups: String? = nil) -> OpaquePointer? {
        guard let fn = _sendCreate else { return nil }
        var s = NDIlib_send_create_t(name: name, groups: groups)
        defer { s.cleanup() }
        return withUnsafePointer(to: &s) { fn(UnsafeRawPointer($0)) }
    }

    func destroySender(_ sender: OpaquePointer) {
        _sendDestroy?(sender)
    }

    func sendAudio(_ sender: OpaquePointer, frame: inout NDIlib_audio_frame_v3_t) {
        guard let fn = _sendAudioV3 else { return }
        withUnsafePointer(to: &frame) { fn(sender, UnsafeRawPointer($0)) }
    }

    /// Sends one XML metadata frame to every currently connected receiver.
    func sendMetadata(_ sender: OpaquePointer, xml: String) {
        guard let fn = _sendMetadata else { return }
        withMetadataFrame(xml) { fn(sender, $0) }
    }

    /// Adds an XML element every receiver gets when it connects.
    func addConnectionMetadata(_ sender: OpaquePointer, xml: String) {
        guard let fn = _sendAddConnectionMetadata else { return }
        withMetadataFrame(xml) { fn(sender, $0) }
    }

    func clearConnectionMetadata(_ sender: OpaquePointer) {
        _sendClearConnectionMetadata?(sender)
    }

    /// The SDK copies the frame during the call, so a scoped C string is enough.
    private func withMetadataFrame(_ xml: String, _ body: (UnsafeRawPointer) -> Void) {
        guard let data = strdup(xml) else { return }
        defer { free(data) }
        var frame = NDIlib_metadata_frame_t(data: data)
        withUnsafePointer(to: &frame) { body(UnsafeRawPointer($0)) }
    }

    /// Number of currently connected receivers. Pass `timeoutMs: 0` to poll.
    func connectionCount(_ sender: OpaquePointer, timeoutMs: UInt32 = 0) -> Int32 {
        _sendGetNoConnections?(sender, timeoutMs) ?? 0
    }
}

// MARK: - Low-level find / receive wrappers
//
// Same shape as the send wrappers: thin forwards through the resolved
// function pointers. Lifecycle and threading live in NDISourceFinder and
// (later) the receiver wrapper.

extension NDILibrary {

    /// True when the loaded runtime exports every find/receive entry point.
    public var supportsReceiving: Bool {
        _findCreateV2 != nil && _findDestroy != nil && _findWaitForSources != nil
            && _findGetCurrentSources != nil && _recvCreateV3 != nil && _recvDestroy != nil
            && _recvCaptureV3 != nil && _recvFreeAudioV3 != nil
    }

    func createFinder(showLocalSources: Bool) -> OpaquePointer? {
        guard let fn = _findCreateV2 else { return nil }
        var settings = NDIlib_find_create_t(show_local_sources: showLocalSources, p_groups: nil, p_extra_ips: nil)
        return withUnsafePointer(to: &settings) { fn(UnsafeRawPointer($0)) }
    }

    func destroyFinder(_ finder: OpaquePointer) {
        _findDestroy?(finder)
    }

    /// Blocks up to `timeoutMs`; true when the source list changed.
    func waitForSources(_ finder: OpaquePointer, timeoutMs: UInt32) -> Bool {
        _findWaitForSources?(finder, timeoutMs) ?? false
    }

    /// Copies the finder's current list. The SDK's array is only valid until
    /// the next call on this finder, so strings are copied immediately.
    func currentSources(_ finder: OpaquePointer) -> [NDISource] {
        guard let fn = _findGetCurrentSources else { return [] }
        var count: UInt32 = 0
        guard let raw = fn(finder, &count), count > 0 else { return [] }
        let list = raw.assumingMemoryBound(to: NDIlib_source_t.self)
        return (0..<Int(count)).compactMap { index in
            guard let name = list[index].p_ndi_name.map({ String(cString: $0) }), !name.isEmpty else {
                return nil
            }
            return NDISource(name: name, urlAddress: list[index].p_url_address.map { String(cString: $0) })
        }
    }

    /// Creates a receiver connected to `source`. `audioOnly` asks the sender
    /// for audio only, so video sources cost almost no bandwidth.
    func createReceiver(source: NDISource, receiverName: String?, audioOnly: Bool) -> OpaquePointer? {
        guard let fn = _recvCreateV3 else { return nil }
        let name = strdup(source.name)
        let url = source.urlAddress.flatMap { strdup($0) }
        let recvName = receiverName.flatMap { strdup($0) }
        defer {
            free(name)
            free(url)
            free(recvName)
        }
        var settings = NDIlib_recv_create_v3_t(
            source_to_connect_to: NDIlib_source_t(p_ndi_name: UnsafePointer(name), p_url_address: url.map { UnsafePointer($0) }),
            color_format: NDIlib_recv_color_format_fastest,
            bandwidth: audioOnly ? NDIlib_recv_bandwidth_audio_only : NDIlib_recv_bandwidth_highest,
            allow_video_fields: false,
            p_ndi_recv_name: recvName.map { UnsafePointer($0) }
        )
        return withUnsafePointer(to: &settings) { fn(UnsafeRawPointer($0)) }
    }

    func destroyReceiver(_ receiver: OpaquePointer) {
        _recvDestroy?(receiver)
    }

    /// Waits up to `timeoutMs` for the next audio frame (video and metadata
    /// are not requested). Returns the NDIlib_frame_type_e value; on
    /// `NDIlib_frame_type_audio` the frame must be released with `freeAudio`.
    func captureAudio(_ receiver: OpaquePointer, frame: inout NDIlib_audio_frame_v3_t, timeoutMs: UInt32) -> Int32 {
        guard let fn = _recvCaptureV3 else { return NDIlib_frame_type_error }
        return withUnsafeMutablePointer(to: &frame) { fn(receiver, nil, UnsafeMutableRawPointer($0), nil, timeoutMs) }
    }

    func freeAudio(_ receiver: OpaquePointer, frame: inout NDIlib_audio_frame_v3_t) {
        guard let fn = _recvFreeAudioV3 else { return }
        withUnsafePointer(to: &frame) { fn(receiver, UnsafeRawPointer($0)) }
    }

    /// Number of senders this receiver is connected to (0 or 1).
    func receiverConnectionCount(_ receiver: OpaquePointer) -> Int32 {
        _recvGetNoConnections?(receiver) ?? 0
    }
}
