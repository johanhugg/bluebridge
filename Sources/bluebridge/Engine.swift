import BluetoothPrivate
import CoreBluetooth
import Foundation
import ldac

enum BridgeSource {
    case none
    case tone(rate: Int, seconds: Double, amplitude: Double)
    case systemTap(gain: Float)
    case device(name: String, rate: Int?, makeDefaultOutput: Bool, gain: Float)
}

enum BridgeQuality: String, CaseIterable, Identifiable {
    case hq, sq, mq

    var id: String { rawValue }

    var eqmid: Int32 {
        switch self {
        case .hq: return Int32(LDACBT_EQMID_HQ)
        case .sq: return Int32(LDACBT_EQMID_SQ)
        case .mq: return Int32(LDACBT_EQMID_MQ)
        }
    }

    var label: String {
        switch self {
        case .hq: return "Best (up to 990 kbit/s)"
        case .sq: return "Standard (up to 660 kbit/s)"
        case .mq: return "Most stable (330 kbit/s)"
        }
    }
}

struct BridgeOptions {
    var address: String
    var source: BridgeSource = .none
    var quality: BridgeQuality = .sq
    var seconds: Double?
    var disconnectFirst = false
    var adaptive = true
}

enum BridgePhase: Equatable {
    case connecting
    case takingOver
    case discovering
    case configuring
    case streaming(sampleRate: Int)
    case finished
}

final class BridgeEngine {
    var log: (String) -> Void = { _ in }
    var onPhase: (BridgePhase) -> Void = { _ in }
    var onEndpoints: ([Endpoint]) -> Void = { _ in }
    var onStats: (StreamStats, AudioCapture?) -> Void = { _, _ in }

    func run(_ options: BridgeOptions) throws {
        stopRequested = false
        let manager = try makeManager()
        let peer = try findPeer(manager, address: options.address)
        log("Device: \(peer)")

        var tookOver = false
        let opener = ChannelOpener(peer)
        var session: (signalling: SignallingChannel, endpoints: [Endpoint])?
        for attempt in 0..<3 where session == nil && !stopRequested {
            if attempt > 0 {
                log("The device did not answer, trying again…")
                opener.discard()
                Thread.sleep(forTimeInterval: 1)
            }
            let channel = try openSignalling(manager: manager, peer: peer, opener: opener, options: options, tookOver: &tookOver)
            let signalling = SignallingChannel(channel: channel)
            Thread.sleep(forTimeInterval: 0.3)
            onPhase(.discovering)
            if let endpoints = signalling.discoverEndpoints() {
                session = (signalling, endpoints)
            }
        }
        guard let (signalling, endpoints) = session else {
            throw BridgeError(message: "The device did not answer the codec query.", code: 3)
        }
        onEndpoints(endpoints)

        if case .none = options.source {
            onPhase(.finished)
            return
        }
        try stream(options: options, endpoints: endpoints, signalling: signalling, manager: manager)
        onPhase(.finished)
        if tookOver {
            log("\nmacOS audio to this device is now off. Reconnect it from the Bluetooth menu to get it back.")
        }
    }

    private func openSignalling(
        manager: CBClassicManager, peer: CBClassicPeer, opener: ChannelOpener, options: BridgeOptions, tookOver: inout Bool
    ) throws -> CBL2CAPChannel {
        var systemMayHoldAudio = systemHasConnection(address: options.address)
        for _ in 0..<4 where !stopRequested {
            onPhase(.connecting)
            if peer.state() != peerConnected {
                log("Connecting to the device…")
                manager.connect(peer, options: [:])
                guard wait(upTo: 15, until: { peer.state() == peerConnected || stopRequested }), !stopRequested else {
                    throw BridgeError(message: "Could not connect. Is the device powered on and in range?", code: 2)
                }
                Thread.sleep(forTimeInterval: 2.5)
                systemMayHoldAudio = true
            }
            if systemMayHoldAudio {
                log("Taking the device over from macOS audio…")
                onPhase(.takingOver)
                tookOver = true
                releaseSystemConnection(address: options.address)
                systemMayHoldAudio = false
                Thread.sleep(forTimeInterval: 1)
            }
            log("Opening AVDTP signalling channel (PSM 0x0019)…")
            if let channel = opener.attempt(timeout: 12) { return channel }
            Thread.sleep(forTimeInterval: 1)
        }
        throw BridgeError(message: "Could not open the audio control channel to the device.", code: 2)
    }

    private func stream(options: BridgeOptions, endpoints: [Endpoint], signalling: SignallingChannel, manager: CBClassicManager) throws {
        guard let sink = endpoints.first(where: { $0.isSink && $0.vendorCodec == .ldac }), let info = sink.codecInfo, info.count >= 10 else {
            throw BridgeError(message: "This device does not support LDAC.", code: 4)
        }

        var capture: AudioCapture?
        var toneSettings: (rate: Int, seconds: Double, amplitude: Double)?
        switch options.source {
        case .none:
            return
        case let .tone(rate, seconds, amplitude):
            toneSettings = (rate, seconds, amplitude)
        case let .systemTap(gain):
            capture = try AudioCapture.systemTap(gain: gain, seconds: options.seconds)
        case let .device(name, rate, makeDefaultOutput, gain):
            capture = try AudioCapture.inputDevice(
                named: name, rate: rate, makeDefaultOutput: makeDefaultOutput, gain: gain, seconds: options.seconds
            )
        }
        defer { capture?.stop() }

        let settings = LdacSettings(
            sampleRate: capture?.sampleRate ?? toneSettings?.rate ?? 48000, quality: options.quality.eqmid, adaptive: options.adaptive
        )
        guard let frequencyBit = settings.frequencyBit, info[8] & frequencyBit != 0 else {
            throw BridgeError(message: "The device does not support LDAC at \(settings.sampleRate) Hz.", code: 4)
        }

        let acceptor = sink.seid << 2
        let localSeid: UInt8 = 1 << 2
        let configuration: [UInt8] = [acceptor, localSeid, 0x01, 0x00, 0x07, 0x0A] + info.prefix(8)
            + [frequencyBit, UInt8(LDACBT_CHANNEL_MODE_STEREO)]

        onPhase(.configuring)
        log("\nConfiguring SEID \(sink.seid) for LDAC, \(settings.sampleRate) Hz stereo, quality \(options.quality.rawValue)…")
        guard let configured = signalling.request(.setConfiguration, payload: configuration), configured.accepted else {
            throw BridgeError(message: "The device rejected the LDAC configuration.", code: 5)
        }
        guard let opened = signalling.request(.open, payload: [acceptor]), opened.accepted else {
            throw BridgeError(message: "The device rejected opening the stream.", code: 5)
        }
        log("Opening the media channel…")
        let mediaManager = try makeManager()
        let mediaPeer = try findPeer(mediaManager, address: options.address)
        guard let media = openChannel(mediaPeer) else {
            throw BridgeError(message: "Could not open the audio data channel.", code: 5)
        }
        guard let started = signalling.request(.start, payload: [acceptor]), started.accepted else {
            throw BridgeError(message: "The device rejected starting the stream.", code: 5)
        }

        let source: PcmSource
        if let capture {
            log("Stream started. Ctrl-C stops.")
            source = capture
        } else {
            let tone = toneSettings ?? (48000, 5, 0.05)
            log("Stream started. Playing a 440 Hz tone for \(tone.seconds) s…")
            source = ToneSource(sampleRate: settings.sampleRate, seconds: tone.seconds, amplitude: tone.amplitude)
        }
        onPhase(.streaming(sampleRate: settings.sampleRate))
        let keepAlive = ProcessInfo.processInfo.environment["BLUEBRIDGE_NO_KEEPALIVE"] == nil ? LinkKeepAlive(address: options.address) : nil
        defer { keepAlive?.stop() }
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled], reason: "Streaming audio to Bluetooth headphones"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }
        Thread.current.qualityOfService = .userInteractive

        var failure: Error?
        var total = StreamStats()
        do {
            total = try streamLdac(from: source, over: media, signalling: signalling, settings: settings, log: log) { [weak self] stats in
                self?.onStats(stats, capture)
            }
        } catch {
            failure = error
        }
        if let capture {
            log(String(format: "Loudest captured sample: %.3f (0 means only silence was captured).", capture.peak))
            log("Backlog trimmed \(capture.trimmed) time(s).")
        }
        let closed = signalling.request(.close, payload: [acceptor])
        log(closed?.accepted == true ? "Stream closed cleanly." : "CLOSE was not acknowledged.")
        if let failure {
            throw failure
        }
        if total.dropped > 0 {
            throw BridgeError(message: "\(total.dropped) packets were dropped locally.", code: 6)
        }
    }
}
