import Foundation

let pcmChunkFrames = 128

enum CodecKind: String, CaseIterable, Identifiable {
    case ldac
    case aptxHD = "aptx-hd"
    case aptx

    var id: String { rawValue }

    var name: String {
        switch self {
        case .ldac: return "LDAC"
        case .aptxHD: return "aptX HD"
        case .aptx: return "aptX"
        }
    }

    var vendorCodec: VendorCodec {
        switch self {
        case .ldac: return VendorCodec(vendor: 0x012D, codec: 0x00AA)
        case .aptxHD: return VendorCodec(vendor: 0x00D7, codec: 0x0024)
        case .aptx: return VendorCodec(vendor: 0x004F, codec: 0x0001)
        }
    }

    var sampleRates: [Int] {
        self == .ldac ? [44100, 48000, 88200, 96000] : [44100, 48000]
    }

    func frequencyBit(_ sampleRate: Int) -> UInt8? {
        guard sampleRates.contains(sampleRate) else { return nil }
        switch sampleRate {
        case 44100: return 0x20
        case 48000: return 0x10
        case 88200: return 0x08
        default: return 0x04
        }
    }

    func configuration(capability: [UInt8], sampleRate: Int) -> [UInt8]? {
        guard capability.count >= 9, let bit = frequencyBit(sampleRate), capability[8] & bit != 0 else { return nil }
        let header = Array(capability.prefix(8))
        switch self {
        case .ldac: return header + [bit, 0x01]
        case .aptxHD: return header + [bit | 0x02, 0, 0, 0, 0]
        case .aptx: return header + [bit | 0x02]
        }
    }
}

struct EncodedPacket {
    let payload: [UInt8]
    let frames: Int
}

protocol AudioEncoder: AnyObject {
    var usesRtpHeader: Bool { get }
    var ladderKbps: [Int] { get }
    var ceilingLevel: Int { get }
    var level: Int { get }
    func encode(_ pcm: inout [Int32]) throws -> EncodedPacket?
    func lowerBitrate() -> Bool
    func raiseBitrate() -> Bool
}

struct StreamPlan {
    let kind: CodecKind
    let sink: Endpoint
    let sampleRate: Int
    let configuration: [UInt8]

    func makeEncoder(quality: BridgeQuality, adaptive: Bool) throws -> AudioEncoder {
        switch kind {
        case .ldac: return try LdacEncoder(sampleRate: sampleRate, quality: quality, adaptive: adaptive)
        case .aptxHD: return try AptxEncoder(sampleRate: sampleRate, hd: true)
        case .aptx: return try AptxEncoder(sampleRate: sampleRate, hd: false)
        }
    }
}

func planStream(endpoints: [Endpoint], preferred: CodecKind?, sampleRate: Int) throws -> StreamPlan {
    let wanted = preferred.map { [$0] } ?? CodecKind.allCases
    var offered: [CodecKind] = []
    for kind in wanted {
        for sink in endpoints where sink.isSink && sink.vendorCodec == kind.vendorCodec {
            offered.append(kind)
            if let info = sink.codecInfo, let configuration = kind.configuration(capability: info, sampleRate: sampleRate) {
                return StreamPlan(kind: kind, sink: sink, sampleRate: sampleRate, configuration: configuration)
            }
        }
    }
    let names = wanted.map(\.name).joined(separator: ", ")
    guard let first = offered.first else {
        throw BridgeError(message: "This device does not support \(preferred?.name ?? "any of \(names)").", code: 4)
    }
    throw BridgeError(message: "The device does not support \(first.name) at \(sampleRate) Hz. Try 48 kHz.", code: 4)
}
