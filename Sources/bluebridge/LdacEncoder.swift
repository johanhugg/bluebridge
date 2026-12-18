import Foundation
import ldac

extension BridgeQuality {
    var eqmid: Int32 {
        switch self {
        case .hq: return Int32(LDACBT_EQMID_HQ)
        case .sq: return Int32(LDACBT_EQMID_SQ)
        case .mq: return Int32(LDACBT_EQMID_MQ)
        }
    }

    var ladderLevel: Int {
        switch self {
        case .hq: return 0
        case .sq: return 1
        case .mq: return 4
        }
    }
}

final class LdacEncoder: AudioEncoder {
    let usesRtpHeader = true
    let ladderKbps = [990, 660, 492, 396, 330]
    let ceilingLevel: Int
    private(set) var level: Int
    private let handle: HANDLE_LDAC_BT
    private let samplesPerFrame: Int
    private var encoded = [UInt8](repeating: 0, count: 1024)

    init(sampleRate: Int, quality: BridgeQuality, adaptive: Bool) throws {
        guard let handle = ldacBT_get_handle() else { throw BridgeError(message: "Could not create the LDAC encoder.", code: 6) }
        self.handle = handle
        ceilingLevel = quality.ladderLevel
        level = ceilingLevel
        samplesPerFrame = sampleRate > 48000 ? 256 : 128
        let status = ldacBT_init_handle_encode(
            handle, 679, quality.eqmid, LDACBT_CHANNEL_MODE_STEREO, LDACBT_SMPL_FMT_S32, Int32(sampleRate)
        )
        guard status == 0 else {
            let code = ldacBT_get_error_code(handle)
            ldacBT_free_handle(handle)
            throw BridgeError(message: "LDAC encoder init failed: \(code)", code: 6)
        }
        if adaptive, level == 0 {
            _ = lowerBitrate()
        }
    }

    deinit {
        ldacBT_free_handle(handle)
    }

    func encode(_ pcm: inout [Int32]) throws -> EncodedPacket? {
        var used: Int32 = 0
        var size: Int32 = 0
        var frames: Int32 = 0
        guard ldacBT_encode(handle, &pcm, &used, &encoded, &size, &frames) == 0 else {
            throw BridgeError(message: "LDAC encode failed: \(ldacBT_get_error_code(handle))", code: 6)
        }
        guard size > 0 else { return nil }
        return EncodedPacket(payload: [UInt8(frames)] + encoded.prefix(Int(size)), frames: Int(frames) * samplesPerFrame)
    }

    func lowerBitrate() -> Bool {
        guard level < ladderKbps.count - 1, ldacBT_alter_eqmid_priority(handle, LDACBT_EQMID_INC_CONNECTION) == 0 else { return false }
        level += 1
        return true
    }

    func raiseBitrate() -> Bool {
        guard level > ceilingLevel, ldacBT_alter_eqmid_priority(handle, LDACBT_EQMID_INC_QUALITY) == 0 else { return false }
        level -= 1
        return true
    }
}
