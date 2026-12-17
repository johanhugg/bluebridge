import CoreBluetooth
import Foundation
import ldac

var stopRequested = false

struct StreamStats {
    var packets = 0
    var dropped = 0
    var kbps = 0.0
    var seconds = 0.0
    var blockedMs = 0.0
    var maxGapMs = 0.0
    var maxEncodeMs = 0.0
    var level = 0
}

let ldacLadderKbps = [990, 660, 492, 396, 330]

protocol PcmSource {
    func next() -> [Int32]?
}

struct LdacSettings {
    let sampleRate: Int
    let quality: Int32
    var adaptive = true

    var ceilingLevel: Int {
        switch quality {
        case Int32(LDACBT_EQMID_HQ): return 0
        case Int32(LDACBT_EQMID_SQ): return 1
        default: return 4
        }
    }

    var frequencyBit: UInt8? {
        switch sampleRate {
        case 44100: return 0x20
        case 48000: return 0x10
        case 88200: return 0x08
        case 96000: return 0x04
        default: return nil
        }
    }

    var samplesPerFrame: Int { sampleRate > 48000 ? 256 : 128 }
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
        let chunk = Int(LDACBT_ENC_LSU)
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

func streamLdac(
    from source: PcmSource, over media: CBL2CAPChannel, signalling: SignallingChannel, settings: LdacSettings,
    log: (String) -> Void, onStats: (StreamStats) -> Void
) throws -> StreamStats {
    guard let encoder = ldacBT_get_handle() else { throw BridgeError(message: "Could not create the LDAC encoder.", code: 6) }
    defer { ldacBT_free_handle(encoder) }

    let status = ldacBT_init_handle_encode(
        encoder, 679, settings.quality, LDACBT_CHANNEL_MODE_STEREO, LDACBT_SMPL_FMT_S32, Int32(settings.sampleRate)
    )
    guard status == 0 else {
        throw BridgeError(message: "LDAC encoder init failed: \(ldacBT_get_error_code(encoder))", code: 6)
    }

    var encoded = [UInt8](repeating: 0, count: 1024)
    var sequence: UInt16 = 0
    var timestamp: UInt32 = 0
    var packets = 0
    var bytes = 0
    var dropped = 0
    var chunks = 0
    let start = Date()
    var windowStart = Date()
    var windowBytes = 0
    var blocked = 0.0
    var maxGap = 0.0
    var maxEncode = 0.0
    var lastSend = Date()
    let floorLevel = ldacLadderKbps.count - 1
    var level = settings.ceilingLevel
    var pressure = 0.0
    var pressureWindow = Date()
    var arrivedAt = Date()
    var calmSince = Date()
    var penalty = [Double](repeating: 0, count: ldacLadderKbps.count)
    var blockedUntil = [Date](repeating: .distantPast, count: ldacLadderKbps.count)
    let calmBeforeStepUp = 15.0
    if settings.adaptive, level == 0, ldacBT_alter_eqmid_priority(encoder, LDACBT_EQMID_INC_CONNECTION) == 0 {
        level = 1
    }

    while !stopRequested, var pcm = source.next() {
        var used: Int32 = 0
        var size: Int32 = 0
        var frames: Int32 = 0
        let encodeStart = Date()
        let encodeStatus = ldacBT_encode(encoder, &pcm, &used, &encoded, &size, &frames)
        maxEncode = max(maxEncode, Date().timeIntervalSince(encodeStart))
        guard encodeStatus == 0 else {
            throw BridgeError(message: "LDAC encode failed: \(ldacBT_get_error_code(encoder))", code: 6)
        }

        if size > 0 {
            var packet: [UInt8] = [
                0x80, 0x60,
                UInt8(sequence >> 8), UInt8(sequence & 0xFF),
                UInt8(timestamp >> 24), UInt8((timestamp >> 16) & 0xFF), UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF),
                0x00, 0x00, 0x00, 0x01,
                UInt8(frames),
            ]
            packet += encoded.prefix(Int(size))
            let waitStart = Date()
            let patience = waitStart.addingTimeInterval(0.05)
            while !media.outputStream.hasSpaceAvailable, Date() < patience {
                usleep(500)
            }
            let waited = Date().timeIntervalSince(waitStart)
            blocked += waited
            pressure += waited
            if settings.adaptive {
                let now = Date()
                let congested = waited > 0.015 || pressure > 0.03
                if congested {
                    calmSince = now
                    if level < floorLevel, now.timeIntervalSince(arrivedAt) >= 0.25 {
                        let shortLived = now.timeIntervalSince(arrivedAt) < 60
                        penalty[level] = shortLived ? min(max(penalty[level] * 2, 120), 1800) : 60
                        blockedUntil[level] = now.addingTimeInterval(penalty[level])
                        for _ in 0..<(pressure > 0.1 ? 2 : 1) where level < floorLevel {
                            if ldacBT_alter_eqmid_priority(encoder, LDACBT_EQMID_INC_CONNECTION) == 0 { level += 1 }
                        }
                        arrivedAt = now
                        pressure = 0
                        pressureWindow = now
                    }
                } else if level > settings.ceilingLevel, now.timeIntervalSince(calmSince) >= calmBeforeStepUp,
                          now >= blockedUntil[level - 1],
                          ldacBT_alter_eqmid_priority(encoder, LDACBT_EQMID_INC_QUALITY) == 0 {
                    level -= 1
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
            if media.outputStream.hasSpaceAvailable, media.outputStream.write(packet, maxLength: packet.count) == packet.count {
                packets += 1
                bytes += packet.count
                windowBytes += packet.count
            } else {
                dropped += 1
            }
            sequence &+= 1
            timestamp &+= UInt32(Int(frames) * settings.samplesPerFrame)
        }

        chunks += 1
        if chunks % 64 == 0 {
            let window = Date().timeIntervalSince(windowStart)
            if window >= 1 {
                onStats(StreamStats(
                    packets: packets, dropped: dropped, kbps: Double(windowBytes * 8) / window / 1000,
                    seconds: Date().timeIntervalSince(start), blockedMs: blocked * 1000, maxGapMs: maxGap * 1000,
                    maxEncodeMs: maxEncode * 1000, level: level
                ))
                windowStart = Date()
                windowBytes = 0
                blocked = 0
                maxGap = 0
                maxEncode = 0
            }
            signalling.serviceIncoming()
            if media.outputStream.streamStatus == .error || media.outputStream.streamStatus == .closed {
                throw BridgeError(message: "The device closed the audio channel.", code: 6)
            }
        }
    }

    let elapsed = Date().timeIntervalSince(start)
    let total = StreamStats(packets: packets, dropped: dropped, kbps: Double(bytes * 8) / max(elapsed, 0.001) / 1000, seconds: elapsed)
    log(String(format: "Sent %d packets (%.0f kbit/s on the wire) in %.1f s, %d dropped locally.", packets, total.kbps, elapsed, dropped))
    return total
}
