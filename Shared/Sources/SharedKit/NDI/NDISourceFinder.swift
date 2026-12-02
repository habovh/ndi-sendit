// NDISourceFinder.swift
// Discovers NDI sources on the network and reports the list on the main
// actor whenever it changes.
//
// The NDI finder API blocks (NDIlib_find_wait_for_sources), so discovery
// runs on its own serial queue: create, poll in short waits, destroy. The
// SDK's source array is only valid until the next call, so names are copied
// before they leave that queue.

import Foundation

/// One NDI source as announced on the network.
public struct NDISource: Hashable, Identifiable, Sendable {
    /// Full NDI name, e.g. "MY-MAC.LOCAL (Sendit)". Receivers connect by it.
    public let name: String
    /// Address hint from discovery ("ip:port"), when the runtime provides one.
    public let urlAddress: String?

    public init(name: String, urlAddress: String? = nil) {
        self.name = name
        self.urlAddress = urlAddress
    }

    public var id: String { name }

    /// The machine part, "MY-MAC.LOCAL" in "MY-MAC.LOCAL (Sendit)". Split at
    /// the first " (": hostnames can't contain spaces or parentheses, but
    /// source names can.
    public var machineName: String {
        guard let open = name.range(of: " (") else { return name }
        return String(name[..<open.lowerBound])
    }

    /// The source part, "Sendit" in "MY-MAC.LOCAL (Sendit)".
    public var sourceName: String {
        guard let open = name.range(of: " ("), name.hasSuffix(")") else { return name }
        return String(name[open.upperBound..<name.index(before: name.endIndex)])
    }
}

public final class NDISourceFinder: @unchecked Sendable {
    /// How long each blocking wait lasts; also bounds how long `stop()` takes.
    private static let pollTimeoutMs: UInt32 = 500

    private let lib: NDILibrary
    private let queue = DispatchQueue(
        label: "\(Bundle.main.bundleIdentifier ?? "SharedKit").ndi-finder",
        qos: .utility
    )

    private let stateLock = NSLock()
    private var isRunning = false                       // stateLock
    private var latestSequence = 0                      // stateLock

    // Confined to `queue`.
    private var finder: OpaquePointer?
    private var lastPublished: [NDISource]?
    private var onChange: (@MainActor @Sendable ([NDISource]) -> Void)?

    public init(lib: NDILibrary = .shared) {
        self.lib = lib
    }

    /// Starts discovery. `onChange` runs on the main actor with the full list,
    /// sorted by name: once soon after starting (possibly empty), then on
    /// every change. Calling `start` while running does nothing.
    public func start(
        showLocalSources: Bool = true,
        onChange: @escaping @MainActor @Sendable ([NDISource]) -> Void
    ) {
        let shouldStart = stateLock.withLock {
            guard !isRunning else { return false }
            isRunning = true
            return true
        }
        guard shouldStart else { return }

        queue.async { [self] in
            guard lib.isLoaded, lib.supportsReceiving,
                  let created = lib.createFinder(showLocalSources: showLocalSources) else {
                sharedKitLog("NDI source discovery unavailable (runtime missing or too old)")
                stateLock.withLock { isRunning = false }
                return
            }
            finder = created
            lastPublished = nil
            self.onChange = onChange
            poll()
        }
    }

    /// Stops discovery and destroys the NDI finder. Returns once it is gone,
    /// so unloading the NDI runtime afterwards is safe.
    public func stop() async {
        stateLock.withLock { isRunning = false }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if let finder {
                    lib.destroyFinder(finder)
                    self.finder = nil
                }
                onChange = nil
                lastPublished = nil
                continuation.resume()
            }
        }
    }

    /// Runs on `queue`: one bounded wait, publish if changed, reschedule.
    private func poll() {
        guard stateLock.withLock({ isRunning }), let finder else { return }
        _ = lib.waitForSources(finder, timeoutMs: Self.pollTimeoutMs)
        let sources = lib.currentSources(finder)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if sources != lastPublished, let onChange {
            lastPublished = sources
            // Main-actor hops aren't guaranteed to run in order, so only the
            // newest list is delivered; each one is a full snapshot anyway.
            let sequence = stateLock.withLock {
                latestSequence += 1
                return latestSequence
            }
            Task { @MainActor [weak self] in
                guard let self,
                      self.stateLock.withLock({ self.isRunning && self.latestSequence == sequence }) else { return }
                onChange(sources)
            }
        }
        queue.async { [self] in poll() }
    }
}
