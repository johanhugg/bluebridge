import Foundation
import openaptx

final class AptxEncoder: AudioEncoder {
    let usesRtpHeader: Bool
    let ladderKbps: [Int]
    let ceilingLevel = 0
    let level = 0
    private let context: OpaquePointer
    private let chunksPerPacket: Int
    private var input = [UInt8](repeating: 0, count: pcmChunkFrames * 6)
    private var output = [UInt8](repeating: 0, count: pcmChunkFrames * 2)
    private var payload: [UInt8] = []
    private var frames = 0
    private var chunks = 0

    init(sampleRate: Int, hd: Bool) throws {
        guard let context = aptx_init(hd ? 1 : 0) else { throw BridgeError(message: "Could not create the aptX encoder.", code: 6) }
        self.context = context
        usesRtpHeader = hd
        chunksPerPacket = hd ? 3 : 5
        ladderKbps = [sampleRate * (hd ? 12 : 8) / 1000]
    }

    deinit {
        aptx_finish(context)
    }

    func encode(_ pcm: inout [Int32]) throws -> EncodedPacket? {
        if input.count != pcm.count * 3 {
            input = [UInt8](repeating: 0, count: pcm.count * 3)
        }
        for (index, sample) in pcm.enumerated() {
            input[index * 3] = UInt8(truncatingIfNeeded: sample >> 8)
            input[index * 3 + 1] = UInt8(truncatingIfNeeded: sample >> 16)
            input[index * 3 + 2] = UInt8(truncatingIfNeeded: sample >> 24)
        }
        var written = 0
        let processed = aptx_encode(context, input, input.count, &output, output.count, &written)
        guard processed == input.count else { throw BridgeError(message: "aptX encode failed.", code: 6) }
        payload += output.prefix(written)
        frames += pcm.count / 2
        chunks += 1
        guard chunks >= chunksPerPacket else { return nil }
        defer {
            payload.removeAll(keepingCapacity: true)
            frames = 0
            chunks = 0
        }
        return EncodedPacket(payload: payload, frames: frames)
    }

    func lowerBitrate() -> Bool { false }
    func raiseBitrate() -> Bool { false }
}
