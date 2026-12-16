import CoreBluetooth
import Foundation
import ldac

struct LdacSettings {
    let sampleRate: Int
    let quality: Int32
    let seconds: Double
    let toneHz: Double
    let amplitude: Double

    var frequencyBit: UInt8 {
        switch sampleRate {
        case 44100: return 0x20
        case 88200: return 0x08
        case 96000: return 0x04
        default: return 0x10
        }
    }

    var samplesPerFrame: Int { sampleRate > 48000 ? 512 : 256 }
}

func streamTone(over media: CBL2CAPChannel, signalling: SignallingChannel, settings: LdacSettings) -> Bool {
    guard let encoder = ldacBT_get_handle() else { return false }
    defer { ldacBT_free_handle(encoder) }

    let status = ldacBT_init_handle_encode(
        encoder, 679, settings.quality, LDACBT_CHANNEL_MODE_STEREO, LDACBT_SMPL_FMT_S16, Int32(settings.sampleRate)
    )
    guard status == 0 else {
        print("LDAC encoder init failed: \(ldacBT_get_error_code(encoder))")
        return false
    }

    let chunk = Int(LDACBT_ENC_LSU)
    let totalChunks = Int(settings.seconds * Double(settings.sampleRate)) / chunk
    let fadeSamples = Double(settings.sampleRate) * 0.2
    let totalSamples = Double(totalChunks * chunk)
    var pcm = [Int16](repeating: 0, count: chunk * 2)
    var encoded = [UInt8](repeating: 0, count: 1024)
    var sequence: UInt16 = 0
    var timestamp: UInt32 = 0
    var packets = 0
    var bytes = 0
    var dropped = 0
    let start = Date()

    for chunkIndex in 0..<totalChunks {
        for sample in 0..<chunk {
            let position = Double(chunkIndex * chunk + sample)
            let fade = min(1, position / fadeSamples, (totalSamples - position) / fadeSamples)
            let value = sin(2 * .pi * settings.toneHz * position / Double(settings.sampleRate)) * settings.amplitude * fade
            let scaled = Int16(value * Double(Int16.max))
            pcm[sample * 2] = scaled
            pcm[sample * 2 + 1] = scaled
        }

        var used: Int32 = 0
        var size: Int32 = 0
        var frames: Int32 = 0
        guard ldacBT_encode(encoder, &pcm, &used, &encoded, &size, &frames) == 0 else {
            print("LDAC encode failed: \(ldacBT_get_error_code(encoder))")
            return false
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
            if media.outputStream.hasSpaceAvailable, media.outputStream.write(packet, maxLength: packet.count) == packet.count {
                packets += 1
                bytes += packet.count
            } else {
                dropped += 1
            }
            sequence &+= 1
            timestamp &+= UInt32(Int(frames) * settings.samplesPerFrame)
        }

        if chunkIndex % 64 == 0 {
            signalling.serviceIncoming()
            if media.outputStream.streamStatus == .error || media.outputStream.streamStatus == .closed {
                print("Media channel closed by the device after \(packets) packets.")
                return false
            }
        }

        let due = start.addingTimeInterval(Double((chunkIndex + 1) * chunk) / Double(settings.sampleRate))
        let delay = due.timeIntervalSinceNow
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
    }

    let elapsed = Date().timeIntervalSince(start)
    let kbps = Double(bytes * 8) / elapsed / 1000
    print(String(format: "Sent %d packets (%.0f kbit/s on the wire) in %.1f s, %d dropped locally.", packets, kbps, elapsed, dropped))
    return dropped == 0
}
