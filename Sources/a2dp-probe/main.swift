import BluetoothPrivate
import CoreBluetooth
import Foundation
import ldac

setvbuf(stdout, nil, _IONBF, 0)

var arguments = Array(CommandLine.arguments.dropFirst())

func takeFlag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func takeOption(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}

let disconnectFirst = takeFlag("--disconnect-first")
let playTone = takeFlag("--play-ldac")
let streamSystem = takeFlag("--stream")
let captureDevice = takeOption("--from-device")
let makeDefaultOutput = takeFlag("--set-default")
let requestedRate = takeOption("--rate").flatMap(Int.init)
let requestedSeconds = takeOption("--seconds").flatMap(Double.init)
let requestedVolume = takeOption("--volume").flatMap(Double.init)
let qualityName = takeOption("--quality") ?? "sq"
let qualities: [String: Int32] = ["hq": Int32(LDACBT_EQMID_HQ), "sq": Int32(LDACBT_EQMID_SQ), "mq": Int32(LDACBT_EQMID_MQ)]

guard let address = arguments.first else {
    print("""
    Usage: a2dp-probe <bluetooth-address> [--disconnect-first]
           a2dp-probe <bluetooth-address> --disconnect-first --play-ldac
                      [--quality hq|sq|mq] [--rate 44100|48000|88200|96000] [--seconds 5] [--volume 0.05]
           a2dp-probe <bluetooth-address> --disconnect-first --stream
                      [--quality hq|sq|mq] [--seconds N] [--volume 0.3]
           a2dp-probe <bluetooth-address> --disconnect-first --from-device BlackHole [--set-default]
                      [--quality hq|sq|mq] [--rate 44100|48000|88200|96000] [--seconds N] [--volume 1]

    Paired devices:
    """)
    listDevices()
    exit(0)
}
guard let quality = qualities[qualityName] else {
    fail("Unknown quality \(qualityName). Use hq, sq or mq.", code: 1)
}

let manager = makeManager()
let peer = findPeer(manager, address: address)
print("Device: \(peer)")

func connectLink() {
    guard peer.state() != peerConnected else { return }
    print("Connecting to the device…")
    manager.connect(peer, options: [:])
    guard wait(upTo: 15, until: { peer.state() == peerConnected }) else {
        fail("Could not connect. Is the device powered on and in range?", code: 2)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(2))
}

connectLink()
print("Opening AVDTP signalling channel (PSM 0x0019)…")
var tookOver = false
var signallingAttempt = disconnectFirst ? nil : openChannel(peer)
for _ in 0..<3 where signallingAttempt == nil {
    print("Taking the device over from macOS audio…")
    connectLink()
    tookOver = true
    releaseSystemConnection(address: address)
    for _ in 0..<20 where signallingAttempt == nil && peer.state() == peerConnected {
        signallingAttempt = openChannel(peer)
        if signallingAttempt == nil {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }
}
guard let signallingChannel = signallingAttempt else {
    fail("Could not open the AVDTP channel.", code: 2)
}
let signalling = SignallingChannel(channel: signallingChannel)
RunLoop.current.run(until: Date().addingTimeInterval(0.3))

guard let endpoints = signalling.discoverEndpoints() else {
    fail("The device did not accept AVDTP_DISCOVER.", code: 3)
}
for endpoint in endpoints {
    print("SEID \(endpoint.seid) (\(endpoint.isSink ? "sink" : "source"), \(endpoint.inUse ? "in use" : "idle"))")
    for capability in endpoint.capabilities {
        switch capability.category {
        case 0x01: break
        case 0x04: print("  content protection: \(hex(capability.data))")
        case 0x07: print("  codec: \(describeCodec(capability.data))")
        case 0x08: print("  delay reporting")
        default: print(String(format: "  capability 0x%02X: %@", capability.category, hex(capability.data)))
        }
    }
}

if playTone || streamSystem || captureDevice != nil {
    guard let sink = endpoints.first(where: { $0.isSink && $0.vendorCodec == .ldac }), let info = sink.codecInfo, info.count >= 10 else {
        fail("\nThe device has no LDAC endpoint.", code: 4)
    }

    var tap: AudioCapture?
    if let captureDevice {
        tap = AudioCapture.inputDevice(
            named: captureDevice, rate: requestedRate, makeDefaultOutput: makeDefaultOutput,
            gain: Float(requestedVolume ?? 1), seconds: requestedSeconds
        )
    } else if streamSystem {
        tap = AudioCapture.systemTap(gain: Float(requestedVolume ?? 0.3), seconds: requestedSeconds)
    }
    if tap == nil, !playTone {
        fail("\nCould not capture audio.", code: 4)
    }
    let settings = LdacSettings(sampleRate: tap?.sampleRate ?? requestedRate ?? 48000, quality: quality)
    guard let frequencyBit = settings.frequencyBit, info[8] & frequencyBit != 0 else {
        tap?.stop()
        fail("\nThe device does not support LDAC at \(settings.sampleRate) Hz.", code: 4)
    }

    let acceptor = sink.seid << 2
    let localSeid: UInt8 = 1 << 2
    let configuration: [UInt8] = [acceptor, localSeid, 0x01, 0x00, 0x07, 0x0A] + info.prefix(8) + [frequencyBit, UInt8(LDACBT_CHANNEL_MODE_STEREO)]

    print("\nConfiguring SEID \(sink.seid) for LDAC, \(settings.sampleRate) Hz stereo, quality \(qualityName)…")
    guard let configured = signalling.request(.setConfiguration, payload: configuration), configured.accepted else {
        fail("SET_CONFIGURATION was rejected.", code: 5)
    }
    guard let openedStream = signalling.request(.open, payload: [acceptor]), openedStream.accepted else {
        fail("OPEN was rejected.", code: 5)
    }
    print("Opening the media channel…")
    let mediaManager = makeManager()
    let mediaPeer = findPeer(mediaManager, address: address)
    guard let media = openChannel(mediaPeer) else {
        fail("Could not open the media channel.", code: 5)
    }
    guard let started = signalling.request(.start, payload: [acceptor]), started.accepted else {
        fail("START was rejected.", code: 5)
    }

    signal(SIGINT) { _ in stopRequested = true }
    let source: PcmSource
    if let tap {
        print(captureDevice == nil
            ? "Stream started. Mac audio now goes to the headphones; the Mac's own output is muted. Ctrl-C stops."
            : "Stream started. Audio played to \(captureDevice ?? "") now goes to the headphones. Ctrl-C stops.")
        source = tap
    } else {
        let seconds = requestedSeconds ?? 5
        print("Stream started. Playing a 440 Hz tone for \(seconds) s…")
        source = ToneSource(sampleRate: settings.sampleRate, seconds: seconds, amplitude: requestedVolume ?? 0.05)
    }
    let clean = streamLdac(from: source, over: media, signalling: signalling, settings: settings)
    if let tap {
        print(String(format: "Loudest captured sample: %.3f (0 means only silence was captured).", tap.peak))
        print("Backlog trimmed \(tap.trimmed) time(s).")
        tap.stop()
    }
    let closed = signalling.request(.close, payload: [acceptor])
    print(closed?.accepted == true ? "Stream closed cleanly." : "CLOSE was not acknowledged.")
    if !clean {
        exit(6)
    }
}

if tookOver {
    print("\nmacOS audio to this device is now off. Reconnect it from the Bluetooth menu to get it back.")
}
exit(0)
