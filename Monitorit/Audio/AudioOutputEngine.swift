// AudioOutputEngine.swift
// Owns the AVAudioEngine that mixes every playing source into one output
// device. Runs only while at least one source node is attached, so an idle
// Monitorit doesn't hold the audio device.

import Foundation
import AVFoundation
import AudioToolbox

@MainActor
final class AudioOutputEngine {
    private(set) var engine = AVAudioEngine()
    private var attachedNodes: [ObjectIdentifier: AVAudioNode] = [:]
    private var configurationObserver: NSObjectProtocol?

    /// Output device UID, or nil to follow the system default output.
    private(set) var deviceUID: String?

    var isMuted = false {
        didSet { engine.mainMixerNode.outputVolume = isMuted ? 0 : 1 }
    }

    /// Called after the engine was rebuilt (device change); players must
    /// re-attach their nodes.
    var onRebuild: (() -> Void)?

    init(deviceUID: String?) {
        self.deviceUID = deviceUID
        configure()
    }

    // MARK: Graph

    func attach(_ node: AVAudioNode, format: AVAudioFormat) {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        attachedNodes[ObjectIdentifier(node)] = node
        startIfNeeded()
    }

    func detach(_ node: AVAudioNode) {
        guard attachedNodes.removeValue(forKey: ObjectIdentifier(node)) != nil else { return }
        if node.engine === engine {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
        if attachedNodes.isEmpty {
            engine.stop()
        }
    }

    // MARK: Output device

    /// Switches output. Following the system default needs a fresh engine
    /// (an explicitly set device would otherwise stick), so the engine is
    /// rebuilt and players re-attach through `onRebuild`.
    func setDevice(uid: String?) {
        guard uid != deviceUID else { return }
        deviceUID = uid
        rebuild()
    }

    private func rebuild() {
        let wasMuted = isMuted
        for node in attachedNodes.values where node.engine === engine {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
        attachedNodes.removeAll()
        engine.stop()
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        engine = AVAudioEngine()
        configure()
        isMuted = wasMuted
        onRebuild?()
    }

    private func configure() {
        _ = engine.mainMixerNode   // implicitly connects mixer -> output
        applyDevice()
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // The device or its format changed (unplugged, new default,
                // sample rate change). The engine has stopped; restart it.
                NSLog("[monitorit] audio configuration changed; restarting output")
                self?.startIfNeeded()
            }
        }
    }

    private func applyDevice() {
        guard let deviceUID else { return }
        guard let device = OutputDevices.device(uid: deviceUID),
              let unit = engine.outputNode.audioUnit else {
            NSLog("[monitorit] output device \(deviceUID) not found; using the system default")
            return
        }
        var id = device.id
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            NSLog("[monitorit] could not select output '\(device.name)' (\(status))")
        }
    }

    private func startIfNeeded() {
        guard !attachedNodes.isEmpty, !engine.isRunning else { return }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            NSLog("[monitorit] audio output failed to start: \(error.localizedDescription)")
        }
    }

    func stop() {
        engine.stop()
    }
}
