import Foundation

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

if Bundle.main.bundleURL.pathExtension == "app" || takeFlag("--gui") {
    runApp()
}

let disconnectFirst = takeFlag("--disconnect-first")
let playTone = takeFlag("--play-tone")
let streamSystem = takeFlag("--stream")
let captureDevice = takeOption("--from-device")
let makeDefaultOutput = takeFlag("--set-default")
let requestedRate = takeOption("--rate").flatMap(Int.init)
let requestedSeconds = takeOption("--seconds").flatMap(Double.init)
let requestedVolume = takeOption("--volume").flatMap(Double.init)
let qualityName = takeOption("--quality") ?? "sq"
let codecName = takeOption("--codec")
let debug = takeFlag("--debug")
let fixedBitrate = takeFlag("--no-adapt")

guard let address = arguments.first else {
    print("""
    Usage: bluebridge <bluetooth-address> [--disconnect-first]
           bluebridge <bluetooth-address> --play-tone
                      [--quality hq|sq|mq] [--rate 44100|48000|88200|96000] [--seconds 5] [--volume 0.05]
           bluebridge <bluetooth-address> --stream
                      [--quality hq|sq|mq] [--seconds N] [--volume 0.3]
           bluebridge <bluetooth-address> --from-device BlackHole [--set-default]
                      [--quality hq|sq|mq] [--rate 44100|48000|88200|96000] [--seconds N] [--volume 1]
           bluebridge --gui

    Streaming modes also take --codec ldac|aptx-hd|aptx (default: the best one the device offers).
    --quality applies to LDAC.

    Paired devices:
    """)
    for device in pairedDevices() {
        print("\(device.address)  \(device.name)  [\(device.connected ? "connected" : "not connected")]")
    }
    exit(0)
}
guard let quality = BridgeQuality(rawValue: qualityName) else {
    print("Unknown quality \(qualityName). Use hq, sq or mq.")
    exit(1)
}
var codec: CodecKind?
if let codecName {
    guard let kind = CodecKind(rawValue: codecName) else {
        print("Unknown codec \(codecName). Use \(CodecKind.allCases.map(\.rawValue).joined(separator: ", ")).")
        exit(1)
    }
    codec = kind
}

var options = BridgeOptions(address: address, quality: quality, seconds: requestedSeconds, disconnectFirst: disconnectFirst)
options.codec = codec
options.adaptive = !fixedBitrate
if let captureDevice {
    options.source = .device(name: captureDevice, rate: requestedRate, makeDefaultOutput: makeDefaultOutput, gain: Float(requestedVolume ?? 1))
} else if streamSystem {
    options.source = .systemTap(gain: Float(requestedVolume ?? 0.3))
} else if playTone {
    options.source = .tone(rate: requestedRate ?? 48000, seconds: requestedSeconds ?? 5, amplitude: requestedVolume ?? 0.05)
}

let engine = BridgeEngine()
engine.log = { print($0) }
engine.onEndpoints = { endpoints in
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
}
if debug {
    engine.onStats = { stats, capture in
        let capture = capture?.takeDiagnostics()
        print(String(
            format: "t=%3.0fs %4.0f kbit/s target=%d drop=%d blocked=%3.0fms gap=%3.0fms enc=%4.1fms backlog=%3.0fms cbgap=%3.0fms",
            stats.seconds, stats.kbps, stats.targetKbps, stats.dropped, stats.blockedMs, stats.maxGapMs, stats.maxEncodeMs,
            capture?.backlogMs ?? 0, capture?.callbackGapMs ?? 0
        ))
    }
}
signal(SIGINT) { _ in stopRequested = true }

do {
    try engine.run(options)
    exit(0)
} catch let error as BridgeError {
    print(error.message)
    exit(error.code)
} catch {
    print("\(error)")
    exit(1)
}
