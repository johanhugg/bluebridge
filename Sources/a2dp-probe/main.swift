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
let playLdac = takeFlag("--play-ldac")
let sampleRate = takeOption("--rate").flatMap(Int.init) ?? 48000
let seconds = takeOption("--seconds").flatMap(Double.init) ?? 5
let volume = takeOption("--volume").flatMap(Double.init) ?? 0.05
let qualityName = takeOption("--quality") ?? "sq"
let qualities: [String: Int32] = ["hq": Int32(LDACBT_EQMID_HQ), "sq": Int32(LDACBT_EQMID_SQ), "mq": Int32(LDACBT_EQMID_MQ)]

guard let address = arguments.first else {
    print("""
    Usage: a2dp-probe <bluetooth-address> [--disconnect-first]
           a2dp-probe <bluetooth-address> --disconnect-first --play-ldac
                      [--quality hq|sq|mq] [--rate 44100|48000|88200|96000] [--seconds 5] [--volume 0.05]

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

var tookOver = false
if disconnectFirst, peer.state() == peerConnected {
    print("Disconnecting the device from macOS audio…")
    manager.cancelPeerConnection(peer)
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    tookOver = true
}

print("Opening AVDTP signalling channel (PSM 0x0019)…")
guard let signallingChannel = openChannel(peer) else {
    fail("Could not open the channel. If macOS is using the device for audio, retry with --disconnect-first.", code: 2)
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

if playLdac {
    guard let sink = endpoints.first(where: { $0.isSink && $0.vendorCodec == .ldac }), let info = sink.codecInfo, info.count >= 10 else {
        fail("\nThe device has no LDAC endpoint.", code: 4)
    }
    let settings = LdacSettings(sampleRate: sampleRate, quality: quality, seconds: seconds, toneHz: 440, amplitude: volume)
    guard info[8] & settings.frequencyBit != 0 else {
        fail("\nThe device does not support LDAC at \(sampleRate) Hz.", code: 4)
    }

    let acceptor = sink.seid << 2
    let localSeid: UInt8 = 1 << 2
    let configuration: [UInt8] = [acceptor, localSeid, 0x01, 0x00, 0x07, 0x0A] + info.prefix(8) + [settings.frequencyBit, UInt8(LDACBT_CHANNEL_MODE_STEREO)]

    print("\nConfiguring SEID \(sink.seid) for LDAC, \(sampleRate) Hz stereo, quality \(qualityName)…")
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
    print("Stream started. Playing a \(Int(settings.toneHz)) Hz tone for \(seconds) s…")
    let clean = streamTone(over: media, signalling: signalling, settings: settings)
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
