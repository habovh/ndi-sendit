// NDILibrary.swift
// Runtime loader for the NDI SDK's libndi.dylib.
//
// Why dlopen instead of a bridging header?
//   - The NDI SDK ships only dynamic libraries (no static linking allowed per
//     the license), and the install path is well-known.
//   - Loading dynamically keeps the Xcode project free of an Objective-C
//     bridging header and lets the apps build and launch on machines that
//     haven't installed the NDI SDK yet (it surfaces a proper error instead
//     of failing at load time).
//
// On first launch we show a one-shot alert pointing the user to
// https://ndi.video/sdk if libndi.dylib can't be found.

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
                return "NDI runtime not found. Install NDI Tools (ndi.video/tools) or the NDI SDK, then check again."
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

    // MARK: Path discovery

    private static let candidatePaths: [String] = [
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

        for path in Self.candidatePaths {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                handle = h
                sharedKitLog("NDI library loaded from \(path)")
                break
            }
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
