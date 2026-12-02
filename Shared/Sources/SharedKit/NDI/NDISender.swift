// NDISender.swift
// Thin RAII wrapper around an NDI sender instance.
//
// One instance per NDI source (one for the shared microphone in our app).
// Not thread-safe on its own; callers synchronize on a dedicated queue.

import Foundation
import CoreMedia

public final class NDISender: @unchecked Sendable {
    /// Sender creation/destruction is serialized here, never on the main
    /// thread. Audio sends remain inline on the capture delivery queue.
    private static let lifecycleQueue = DispatchQueue(
        label: "\(Bundle.main.bundleIdentifier ?? "SharedKit").ndi-sender-lifecycle",
        qos: .userInitiated
    )

    public let name: String
    private let handle: OpaquePointer
    private let lib: NDILibrary
    private let destructionState = DestructionState()

    private init?(name: String, lib: NDILibrary) {
        dispatchPrecondition(condition: .onQueue(Self.lifecycleQueue))
        precondition(!Thread.isMainThread)
        guard lib.isLoaded else {
            sharedKitLog("NDISender: library not loaded")
            return nil
        }
        guard let h = lib.createSender(name: name) else {
            sharedKitLog("NDISender: createSender failed for \(name)")
            return nil
        }
        self.name = name
        self.handle = h
        self.lib = lib
    }

    public static func create(name: String, lib: NDILibrary = .shared) async -> NDISender? {
        await withCheckedContinuation { continuation in
            lifecycleQueue.async {
                continuation.resume(returning: NDISender(name: name, lib: lib))
            }
        }
    }

    /// Must be awaited by normal lifecycle teardown. AudioStreamer first
    /// stops capture and drains its callback queue, establishing that no send can
    /// overlap this off-main destruction or a subsequent global NDI unload.
    public func destroy() async {
        guard destructionState.beginDestroy() else { return }
        let resources = SenderResources(handle: handle, lib: lib)
        await withCheckedContinuation { continuation in
            Self.lifecycleQueue.async {
                precondition(!Thread.isMainThread)
                resources.destroy()
                continuation.resume()
            }
        }
    }

    deinit {
        guard destructionState.beginDestroy() else { return }
        let resources = SenderResources(handle: handle, lib: lib)
        // Defensive RAII fallback. Graceful lifecycle paths always await
        // destroy(); this path still guarantees NDI destruction is off-main.
        Self.lifecycleQueue.async {
            precondition(!Thread.isMainThread)
            resources.destroy()
        }
    }

    /// Replaces the XML elements sent to receivers when they connect, and
    /// pushes them to receivers that are already connected. Call it from the
    /// queue that sends audio so it never overlaps destruction.
    public func publishMetadata(_ elements: [String]) {
        lib.clearConnectionMetadata(handle)
        for xml in elements {
            lib.addConnectionMetadata(handle, xml: xml)
            lib.sendMetadata(handle, xml: xml)
        }
    }

    /// Returns how many NDI receivers are currently subscribed.
    public var connectionCount: Int32 {
        lib.connectionCount(handle, timeoutMs: 0)
    }

    // MARK: - Audio

    /// Ships a CMSampleBuffer of PCM audio as planar-float NDI audio.
    /// Accepts 16-bit or float, interleaved or planar; we normalize to planar Float32.
    /// Returns false when the buffer's PCM layout is unsupported.
    @discardableResult
    public func sendAudio(sampleBuffer: CMSampleBuffer) -> Bool {
        guard let audio = NDIAudioFrame(sampleBuffer: sampleBuffer) else { return false }
        return sendAudio(audio)
    }

    /// Ships already-normalized planar Float32 audio.
    @discardableResult
    func sendAudio(_ audio: NDIAudioFrame) -> Bool {
        guard audio.channels > 0,
              audio.sampleCount > 0,
              audio.planarSamples.count >= audio.channels * audio.sampleCount else {
            return false
        }

        var samples = audio.planarSamples
        samples.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }

            var frame = NDIlib_audio_frame_v3_t(
                sampleRate: Int32(audio.sampleRate),
                channels: Int32(audio.channels),
                samples: Int32(audio.sampleCount),
                data: UnsafeMutableRawPointer(base),
                channelStrideBytes: Int32(audio.sampleCount * MemoryLayout<Float32>.size)
            )

            lib.sendAudio(handle, frame: &frame)
        }
        return true
    }
}

private struct SenderResources: @unchecked Sendable {
    let handle: OpaquePointer
    let lib: NDILibrary

    func destroy() {
        lib.destroySender(handle)
    }
}

private final class DestructionState: @unchecked Sendable {
    private let lock = NSLock()
    private var hasBegun = false

    func beginDestroy() -> Bool {
        lock.withLock {
            guard !hasBegun else { return false }
            hasBegun = true
            return true
        }
    }
}

/// Planar Float32 audio ready for NDI. Samples are stored as
/// [channel 0][channel 1]... with `sampleCount` samples per channel.
struct NDIAudioFrame {
    let sampleRate: Double
    let channels: Int
    let sampleCount: Int
    let planarSamples: [Float32]

    init(sampleRate: Double, channels: Int, sampleCount: Int, planarSamples: [Float32]) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.sampleCount = sampleCount
        self.planarSamples = planarSamples
    }

    init?(sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let channels = Int(asbd.mChannelsPerFrame)
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard channels > 0, numSamples > 0 else { return nil }

        // Grab the AudioBufferList from the sample buffer.
        var bufferListSize: Int = 0
        var blockBuffer: CMBlockBuffer?
        let status0 = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status0 == noErr, bufferListSize > 0 else { return nil }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }

        let status1 = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: rawABL.assumingMemoryBound(to: AudioBufferList.self),
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status1 == noErr else { return nil }

        let ablPtr = UnsafeMutableAudioBufferListPointer(
            rawABL.assumingMemoryBound(to: AudioBufferList.self)
        )

        let isPlanar = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isFloat  = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)

        var planarSamples = Array(repeating: Float32.zero, count: channels * numSamples)

        // Convert into planar Float32
        planarSamples.withUnsafeMutableBufferPointer { out in
            guard let outBase = out.baseAddress else { return }

            if isPlanar, isFloat, bitsPerChannel == 32 {
                // Already planar Float32 — copy channel by channel.
                for c in 0..<channels {
                    guard c < ablPtr.count,
                          let src = ablPtr[c].mData else { continue }
                    let copyCount = min(Int(ablPtr[c].mDataByteSize) / MemoryLayout<Float32>.size, numSamples)
                    let dst = outBase.advanced(by: c * numSamples)
                    memcpy(dst, src, copyCount * MemoryLayout<Float32>.size)
                }
            } else if !isPlanar, isFloat, bitsPerChannel == 32 {
                // Interleaved Float32
                guard let src = ablPtr[0].mData?.assumingMemoryBound(to: Float32.self) else { return }
                for c in 0..<channels {
                    let dst = outBase.advanced(by: c * numSamples)
                    for s in 0..<numSamples {
                        dst[s] = src[s * channels + c]
                    }
                }
            } else if isPlanar, !isFloat, bitsPerChannel == 16 {
                // Planar Int16 — scale to [-1, 1]
                let inv = Float32(1.0 / 32768.0)
                for c in 0..<channels {
                    guard c < ablPtr.count,
                          let src = ablPtr[c].mData?.assumingMemoryBound(to: Int16.self) else { continue }
                    let dst = outBase.advanced(by: c * numSamples)
                    let copyCount = min(Int(ablPtr[c].mDataByteSize) / MemoryLayout<Int16>.size, numSamples)
                    for s in 0..<copyCount {
                        dst[s] = Float32(src[s]) * inv
                    }
                }
            } else if !isPlanar, !isFloat, bitsPerChannel == 16 {
                // Interleaved Int16 — scale to [-1, 1]
                guard let src = ablPtr[0].mData?.assumingMemoryBound(to: Int16.self) else { return }
                let inv = Float32(1.0 / 32768.0)
                for c in 0..<channels {
                    let dst = outBase.advanced(by: c * numSamples)
                    for s in 0..<numSamples {
                        dst[s] = Float32(src[s * channels + c]) * inv
                    }
                }
            }
        }

        self.init(
            sampleRate: asbd.mSampleRate,
            channels: channels,
            sampleCount: numSamples,
            planarSamples: planarSamples
        )
    }
}
