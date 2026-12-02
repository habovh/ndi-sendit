// StereoRingBuffer.swift
// Fixed-size stereo (planar Float32) FIFO between the NDI receive queue
// (producer) and the audio render thread (consumer). Storage is allocated
// once; reads and writes copy under a short unfair lock and never allocate.
// The copies use `withLockUnchecked` because their closures capture raw
// buffer pointers; the lock is held for the whole copy and nothing escapes.

import Foundation
import os

final class StereoRingBuffer: @unchecked Sendable {
    let capacity: Int

    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    // Guarded by `lock`.
    private var readIndex = 0
    private var count = 0
    private let lock = OSAllocatedUnfairLock()

    init(capacity: Int) {
        self.capacity = capacity
        left = .allocate(capacity: capacity)
        right = .allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right.initialize(repeating: 0, count: capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    /// Frames currently buffered.
    var fill: Int {
        lock.withLock { count }
    }

    func reset() {
        lock.withLock {
            readIndex = 0
            count = 0
        }
    }

    /// Appends `frames` frames. When full, the oldest frames are dropped so
    /// playback stays live instead of drifting further behind.
    func write(left inLeft: UnsafePointer<Float>, right inRight: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        lock.withLockUnchecked {
            var srcOffset = 0
            var toWrite = frames
            if toWrite > capacity {
                srcOffset = toWrite - capacity
                toWrite = capacity
            }
            let overflow = count + toWrite - capacity
            if overflow > 0 {
                readIndex = (readIndex + overflow) % capacity
                count -= overflow
            }
            var writeIndex = (readIndex + count) % capacity
            var remaining = toWrite
            while remaining > 0 {
                let chunk = min(remaining, capacity - writeIndex)
                (left + writeIndex).update(from: inLeft + srcOffset, count: chunk)
                (right + writeIndex).update(from: inRight + srcOffset, count: chunk)
                writeIndex = (writeIndex + chunk) % capacity
                srcOffset += chunk
                remaining -= chunk
            }
            count += toWrite
        }
    }

    /// Copies up to `frames` frames out; returns how many were available.
    func read(left outLeft: UnsafeMutablePointer<Float>, right outRight: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        lock.withLockUnchecked {
            let toRead = min(frames, count)
            var dstOffset = 0
            var remaining = toRead
            while remaining > 0 {
                let chunk = min(remaining, capacity - readIndex)
                (outLeft + dstOffset).update(from: left + readIndex, count: chunk)
                (outRight + dstOffset).update(from: right + readIndex, count: chunk)
                readIndex = (readIndex + chunk) % capacity
                dstOffset += chunk
                remaining -= chunk
            }
            count -= toRead
            return toRead
        }
    }

    /// Discards `frames` of the oldest frames (used to resync after a stall).
    func skip(_ frames: Int) {
        lock.withLock {
            let dropped = min(frames, count)
            readIndex = (readIndex + dropped) % capacity
            count -= dropped
        }
    }
}
