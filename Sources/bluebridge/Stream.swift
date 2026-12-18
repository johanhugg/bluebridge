import CoreBluetooth
import Foundation

var stopRequested = false

struct StreamStats {
    var packets = 0
    var dropped = 0
    var kbps = 0.0
    var seconds = 0.0
    var blockedMs = 0.0
    var maxGapMs = 0.0
    var maxEncodeMs = 0.0
    var targetKbps = 0
}

protocol PcmSource {
    func next() -> [Int32]?
}

final class ToneSource: PcmSource {
    private let sampleRate: Double
    private let toneHz = 440.0
    private let amplitude: Double
    private let totalFrames: Int
    private var position = 0
    private let start = Date()

    init(sampleRate: Int, seconds: Double, amplitude: Double) {
        self.sampleRate = Double(sampleRate)
        self.amplitude = amplitude
        totalFrames = Int(seconds * Double(sampleRate))
    }

    func next() -> [Int32]? {
        let chunk = pcmChunkFrames
        guard position + chunk <= totalFrames else { return nil }
        let fadeFrames = sampleRate * 0.2
        var pcm = [Int32](repeating: 0, count: chunk * 2)
        for frame in 0..<chunk {
            let at = Double(position + frame)
            let fade = min(1, at / fadeFrames, (Double(totalFrames) - at) / fadeFrames)
            let value = Int32(sin(2 * .pi * toneHz * at / sampleRate) * amplitude * fade * Double(Int32.max))
            pcm[frame * 2] = value
            pcm[frame * 2 + 1] = value
        }
        position += chunk
        let delay = start.addingTimeInterval(Double(position) / sampleRate).timeIntervalSinceNow
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        return pcm
    }
}

func streamAudio(
    from source: PcmSource, over media: CBL2CAPChannel, signalling: SignallingChannel, encoder: AudioEncoder, adaptive: Bool,
    log: (String) -> Void, onStats: (StreamStats) -> Void
) throws -> StreamStats {
    var sequence: UInt16 = 0
    var timestamp: UInt32 = 0
    var packets = 0
    var sentBytes = 0
    var dropped = 0
    var chunks = 0
    let start = Date()
    var windowStart = Date()
    var windowBytes = 0
    var blocked = 0.0
    var maxGap = 0.0
    var maxEncode = 0.0
    var lastSend = Date()
    let levels = encoder.ladderKbps.count
    let adaptive = adaptive && levels > 1
    var pressure = 0.0
    var pressureWindow = Date()
    var arrivedAt = Date()
    var calmSince = Date()
    var penalty = [Double](repeating: 0, count: levels)
    var blockedUntil = [Date](repeating: .distantPast, count: levels)
    let calmBeforeStepUp = 15.0

    while !stopRequested, var pcm = source.next() {
        let encodeStart = Date()
        let packet = try encoder.encode(&pcm)
        maxEncode = max(maxEncode, Date().timeIntervalSince(encodeStart))

        if let packet {
            var bytes: [UInt8] = []
            if encoder.usesRtpHeader {
                bytes = [
                    0x80, 0x60,
                    UInt8(sequence >> 8), UInt8(sequence & 0xFF),
                    UInt8(timestamp >> 24), UInt8((timestamp >> 16) & 0xFF), UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF),
                    0x00, 0x00, 0x00, 0x01,
                ]
            }
            bytes += packet.payload
            let waitStart = Date()
            let patience = waitStart.addingTimeInterval(0.05)
            while !media.outputStream.hasSpaceAvailable, Date() < patience {
                usleep(500)
            }
            let waited = Date().timeIntervalSince(waitStart)
            blocked += waited
            pressure += waited
            if adaptive {
                let now = Date()
                let congested = waited > 0.015 || pressure > 0.03
                if congested {
                    calmSince = now
                    let level = encoder.level
                    if level < levels - 1, now.timeIntervalSince(arrivedAt) >= 0.25 {
                        let shortLived = now.timeIntervalSince(arrivedAt) < 60
                        penalty[level] = shortLived ? min(max(penalty[level] * 2, 120), 1800) : 60
                        blockedUntil[level] = now.addingTimeInterval(penalty[level])
                        for _ in 0..<(pressure > 0.1 ? 2 : 1) {
                            _ = encoder.lowerBitrate()
                        }
                        arrivedAt = now
                        pressure = 0
                        pressureWindow = now
                    }
                } else if encoder.level > encoder.ceilingLevel, now.timeIntervalSince(calmSince) >= calmBeforeStepUp,
                          now >= blockedUntil[encoder.level - 1], encoder.raiseBitrate() {
                    arrivedAt = now
                    calmSince = now
                }
                if now.timeIntervalSince(pressureWindow) >= 0.25 {
                    pressure = 0
                    pressureWindow = now
                }
            }
            maxGap = max(maxGap, Date().timeIntervalSince(lastSend))
            lastSend = Date()
            if media.outputStream.hasSpaceAvailable, media.outputStream.write(bytes, maxLength: bytes.count) == bytes.count {
                packets += 1
                sentBytes += bytes.count
                windowBytes += bytes.count
            } else {
                dropped += 1
            }
            sequence &+= 1
            timestamp &+= UInt32(packet.frames)
        }

        chunks += 1
        if chunks % 64 == 0 {
            let window = Date().timeIntervalSince(windowStart)
            if window >= 1 {
                onStats(StreamStats(
                    packets: packets, dropped: dropped, kbps: Double(windowBytes * 8) / window / 1000,
                    seconds: Date().timeIntervalSince(start), blockedMs: blocked * 1000, maxGapMs: maxGap * 1000,
                    maxEncodeMs: maxEncode * 1000, targetKbps: encoder.ladderKbps[encoder.level]
                ))
                windowStart = Date()
                windowBytes = 0
                blocked = 0
                maxGap = 0
                maxEncode = 0
            }
            signalling.serviceIncoming()
            if signalling.endedByDevice {
                throw BridgeError(message: "The headphones ended the stream.", code: 6)
            }
            if media.outputStream.streamStatus == .error || media.outputStream.streamStatus == .closed {
                throw BridgeError(message: "The device closed the audio channel.", code: 6)
            }
        }
    }

    let elapsed = Date().timeIntervalSince(start)
    let total = StreamStats(packets: packets, dropped: dropped, kbps: Double(sentBytes * 8) / max(elapsed, 0.001) / 1000, seconds: elapsed)
    log(String(format: "Sent %d packets (%.0f kbit/s on the wire) in %.1f s, %d dropped locally.", packets, total.kbps, elapsed, dropped))
    return total
}
