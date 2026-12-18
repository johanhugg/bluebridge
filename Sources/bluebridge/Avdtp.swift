import CoreBluetooth
import Foundation

enum Signal: UInt8 {
    case discover = 0x01
    case getCapabilities = 0x02
    case setConfiguration = 0x03
    case open = 0x06
    case start = 0x07
    case close = 0x08
    case getAllCapabilities = 0x0C
}

struct Capability {
    let category: UInt8
    let data: [UInt8]
}

struct VendorCodec: Equatable {
    let vendor: UInt32
    let codec: UInt16
}

struct Endpoint {
    let seid: UInt8
    let inUse: Bool
    let isSink: Bool
    var capabilities: [Capability] = []

    var codecInfo: [UInt8]? {
        capabilities.first { $0.category == 0x07 }?.data
    }

    var vendorCodec: VendorCodec? {
        guard let info = codecInfo, info.count >= 8, info[1] == 0xFF else { return nil }
        return VendorCodec(
            vendor: UInt32(info[2]) | UInt32(info[3]) << 8 | UInt32(info[4]) << 16 | UInt32(info[5]) << 24,
            codec: UInt16(info[6]) | UInt16(info[7]) << 8
        )
    }
}

let vendorCodecNames: [UInt64: String] = [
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
        let name = vendorCodecNames[UInt64(vendor) << 16 | UInt64(codec)] ?? "unknown vendor codec"
        return String(format: "%@  (vendor 0x%04X, codec 0x%04X)  [%@]", name, vendor, codec, hex(Array(rest.dropFirst(6))))
    default:
        return String(format: "unknown codec type 0x%02X  [%@]", info[1], hex(rest))
    }
}

func parseCapabilities(_ payload: [UInt8]) -> [Capability] {
    var capabilities: [Capability] = []
    var index = 0
    while index + 1 < payload.count {
        let end = min(index + 2 + Int(payload[index + 1]), payload.count)
        capabilities.append(Capability(category: payload[index], data: Array(payload[(index + 2)..<end])))
        index = end
    }
    return capabilities
}

final class SignallingChannel {
    private let channel: CBL2CAPChannel
    private var label: UInt8 = 0
    var onIncoming: ([UInt8]) -> Void = { _ in }
    private(set) var endedByDevice = false

    init(channel: CBL2CAPChannel) {
        self.channel = channel
    }

    func request(_ signal: Signal, payload: [UInt8]) -> (accepted: Bool, payload: [UInt8])? {
        label = (label + 1) & 0x0F
        let packet: [UInt8] = [label << 4, signal.rawValue] + payload
        guard channel.outputStream.write(packet, maxLength: packet.count) == packet.count else { return nil }

        var assembled: [UInt8] = []
        while let bytes = readPacket(timeout: 5) {
            let packetType = (bytes[0] >> 2) & 0x03
            let messageType = bytes[0] & 0x03
            if messageType == 0 {
                rejectCommand(bytes)
                continue
            }
            guard bytes[0] >> 4 == label else { continue }
            switch packetType {
            case 0: return (messageType == 2, Array(bytes.dropFirst(2)))
            case 1: assembled = Array(bytes.dropFirst(3))
            case 2: assembled += bytes.dropFirst(1)
            default: return (messageType == 2, assembled + bytes.dropFirst(1))
            }
        }
        return nil
    }

    func serviceIncoming() {
        while channel.inputStream.hasBytesAvailable, let bytes = readPacket(timeout: 0) {
            if bytes[0] & 0x03 == 0 {
                rejectCommand(bytes)
            } else {
                onIncoming(bytes)
            }
        }
    }

    func discoverEndpoints() -> [Endpoint]? {
        guard let discovery = request(.discover, payload: []), discovery.accepted else { return nil }
        var endpoints = stride(from: 0, to: discovery.payload.count - 1, by: 2).map { index in
            Endpoint(
                seid: discovery.payload[index] >> 2,
                inUse: discovery.payload[index] & 0x02 != 0,
                isSink: discovery.payload[index + 1] & 0x08 != 0
            )
        }
        for index in endpoints.indices {
            var answer = request(.getAllCapabilities, payload: [endpoints[index].seid << 2])
            if answer?.accepted != true {
                answer = request(.getCapabilities, payload: [endpoints[index].seid << 2])
            }
            if let answer, answer.accepted {
                endpoints[index].capabilities = parseCapabilities(answer.payload)
            }
        }
        return endpoints
    }

    private func rejectCommand(_ bytes: [UInt8]) {
        onIncoming(bytes)
        guard bytes.count >= 2 else { return }
        let signal = bytes[1] & 0x3F
        let abort: UInt8 = 0x0A
        let delayReport: UInt8 = 0x0D
        let accepted = [Signal.close.rawValue, abort, delayReport].contains(signal)
        if accepted, signal != delayReport {
            endedByDevice = true
        }
        let reply: [UInt8] = [(bytes[0] & 0xF0) | (accepted ? 0x02 : 0x01), signal]
        _ = channel.outputStream.write(reply, maxLength: reply.count)
    }

    private func readPacket(timeout: TimeInterval) -> [UInt8]? {
        guard wait(upTo: timeout, until: { channel.inputStream.hasBytesAvailable }) else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = channel.inputStream.read(&buffer, maxLength: buffer.count)
        return count > 0 ? Array(buffer.prefix(count)) : nil
    }
}
