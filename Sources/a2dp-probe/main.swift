import BluetoothPrivate
import CoreBluetooth
import Foundation
import IOBluetooth

let avdtpPSM: UInt16 = 0x0019
let discoverSignal: UInt8 = 0x01
let getCapabilitiesSignal: UInt8 = 0x02
let getAllCapabilitiesSignal: UInt8 = 0x0C
let peerConnected = 2

struct Endpoint {
    let seid: UInt8
    let inUse: Bool
    let isSink: Bool
}

let vendorCodecs: [UInt64: String] = [
    0x012D_00AA: "LDAC",
    0x004F_0001: "aptX",
    0x00D7_0024: "aptX HD",
    0x00D7_00AD: "aptX Adaptive",
    0x000A_0002: "aptX Low Latency",
    0x000A_0104: "aptX TWS+",
    0x0075_0103: "Samsung Scalable",
    0x053A_4C32: "LHDC v2",
    0x053A_4C33: "LHDC v3",
    0x053A_4C35: "LHDC v5",
    0x08A9_0001: "LC3plus",
    0x00E0_0001: "Opus (Google)",
]

func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

func fail(_ message: String, code: Int32) -> Never {
    print(message)
    exit(code)
}

func wait(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return true
}

func describeCodec(_ info: [UInt8]) -> String {
    guard info.count >= 2 else { return "malformed codec capability: \(hex(info))" }
    let rest = Array(info.dropFirst(2))
    guard info[0] >> 4 == 0 else { return "non-audio media type \(info[0] >> 4)" }
    switch info[1] {
    case 0x00: return "SBC  [\(hex(rest))]"
    case 0x01: return "MPEG-1,2 Audio  [\(hex(rest))]"
    case 0x02: return "AAC  [\(hex(rest))]"
    case 0x03: return "MPEG-D USAC  [\(hex(rest))]"
    case 0x04: return "ATRAC  [\(hex(rest))]"
    case 0xFF:
        guard rest.count >= 6 else { return "vendor codec, malformed: \(hex(rest))" }
        let vendor = UInt32(rest[0]) | UInt32(rest[1]) << 8 | UInt32(rest[2]) << 16 | UInt32(rest[3]) << 24
        let codec = UInt16(rest[4]) | UInt16(rest[5]) << 8
        let name = vendorCodecs[UInt64(vendor) << 16 | UInt64(codec)] ?? "unknown vendor codec"
        return String(format: "%@  (vendor 0x%04X, codec 0x%04X)  [%@]", name, vendor, codec, hex(Array(rest.dropFirst(6))))
    default:
        return String(format: "unknown codec type 0x%02X  [%@]", info[1], hex(rest))
    }
}

final class SignallingChannel {
    private let channel: CBL2CAPChannel
    private var label: UInt8 = 0

    init(channel: CBL2CAPChannel) {
        self.channel = channel
        channel.inputStream.open()
        channel.outputStream.open()
    }

    func request(_ signal: UInt8, payload: [UInt8]) -> (accepted: Bool, payload: [UInt8])? {
        label = (label + 1) & 0x0F
        let packet: [UInt8] = [label << 4, signal] + payload
        guard channel.outputStream.write(packet, maxLength: packet.count) == packet.count else { return nil }

        var assembled: [UInt8] = []
        while let bytes = readPacket() {
            let packetType = (bytes[0] >> 2) & 0x03
            let messageType = bytes[0] & 0x03
            guard messageType != 0, bytes[0] >> 4 == label else { continue }
            switch packetType {
            case 0: return (messageType == 2, Array(bytes.dropFirst(2)))
            case 1: assembled = Array(bytes.dropFirst(3))
            case 2: assembled += bytes.dropFirst(1)
            default: return (messageType == 2, assembled + bytes.dropFirst(1))
            }
        }
        return nil
    }

    private func readPacket() -> [UInt8]? {
        guard wait(upTo: 5, until: { channel.inputStream.hasBytesAvailable }) else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = channel.inputStream.read(&buffer, maxLength: buffer.count)
        return count > 0 ? Array(buffer.prefix(count)) : nil
    }
}

func printCapabilities(_ payload: [UInt8]) {
    var index = 0
    while index + 1 < payload.count {
        let end = min(index + 2 + Int(payload[index + 1]), payload.count)
        let data = Array(payload[(index + 2)..<end])
        switch payload[index] {
        case 0x01: break
        case 0x04: print("  content protection: \(hex(data))")
        case 0x07: print("  codec: \(describeCodec(data))")
        case 0x08: print("  delay reporting")
        default: print(String(format: "  capability 0x%02X: %@", payload[index], hex(data)))
        }
        index = end
    }
}

func listDevices() {
    let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
    if devices.isEmpty {
        print("No paired devices found.")
    }
    for device in devices {
        let connected = device.isConnected() ? "connected" : "not connected"
        print("\(device.addressString ?? "?")  \(device.name ?? "(unnamed)")  [\(connected)]")
    }
}

setvbuf(stdout, nil, _IONBF, 0)

var arguments = Array(CommandLine.arguments.dropFirst())
let disconnectFirst = arguments.contains("--disconnect-first")
arguments.removeAll { $0 == "--disconnect-first" }

guard let rawAddress = arguments.first else {
    print("Usage: a2dp-probe <bluetooth-address> [--disconnect-first]\n\nPaired devices:")
    listDevices()
    exit(0)
}
let address = rawAddress.lowercased().replacingOccurrences(of: "-", with: ":")

guard let manager = BTPMakeClassicManager(DispatchQueue(label: "a2dp-probe.bluetooth")) else {
    fail("CBClassicManager is not available on this macOS version.", code: 1)
}
guard wait(upTo: 5, until: { manager.state == .poweredOn }) else {
    fail("Bluetooth is not powered on or not permitted (state \(manager.state.rawValue)).", code: 1)
}
if !wait(upTo: 1, until: { BTPIsAuthorized(manager) }) {
    BTPMarkAuthorized(manager)
}

guard let peer = manager.retrievePeer(withAddress: address) else {
    fail("No known device with address \(address).", code: 1)
}
print("Device: \(peer)")

var tookOver = false
if disconnectFirst, peer.state() == peerConnected {
    print("Disconnecting the device from macOS audio…")
    manager.cancelPeerConnection(peer)
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    tookOver = true
}

var opened: CBL2CAPChannel?
var openError: Error?
var answered = false
peer.connectL2CAPCallback = { channel, error in
    DispatchQueue.main.async {
        opened = channel
        openError = error
        answered = true
    }
}
print("Opening AVDTP signalling channel (PSM 0x0019)…")
peer.openL2CAPChannel(avdtpPSM)

guard wait(upTo: 10, until: { answered }), let opened else {
    let reason = openError.map { "\($0)" } ?? "no answer"
    fail("Could not open the channel: \(reason). If macOS is using the device for audio, retry with --disconnect-first.", code: 2)
}
print("Channel is open.\n")

let signalling = SignallingChannel(channel: opened)
RunLoop.current.run(until: Date().addingTimeInterval(0.3))

guard let discovery = signalling.request(discoverSignal, payload: []), discovery.accepted else {
    fail("The device did not accept AVDTP_DISCOVER.", code: 3)
}
let endpoints = stride(from: 0, to: discovery.payload.count - 1, by: 2).map { index in
    Endpoint(
        seid: discovery.payload[index] >> 2,
        inUse: discovery.payload[index] & 0x02 != 0,
        isSink: discovery.payload[index + 1] & 0x08 != 0
    )
}

for endpoint in endpoints {
    print("SEID \(endpoint.seid) (\(endpoint.isSink ? "sink" : "source"), \(endpoint.inUse ? "in use" : "idle"))")
    var answer = signalling.request(getAllCapabilitiesSignal, payload: [endpoint.seid << 2])
    if answer?.accepted != true {
        answer = signalling.request(getCapabilitiesSignal, payload: [endpoint.seid << 2])
    }
    if let answer, answer.accepted {
        printCapabilities(answer.payload)
    } else {
        print("  no capabilities returned")
    }
}

if tookOver {
    print("\nmacOS audio to this device is now off. Reconnect it from the Bluetooth menu to get it back.")
}
exit(0)
