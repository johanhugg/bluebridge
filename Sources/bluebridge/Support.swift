import Foundation

struct BridgeError: Error {
    let message: String
    let code: Int32
}

func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

func wait(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return true
}

final class Locked<Value> {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

final class FileLog {
    static let shared = FileLog()
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/BlueBridge.log")
    private let queue = DispatchQueue(label: "bluebridge.log")
    private var handle: FileHandle?
    private let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private init() {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size == 0 || size > 5_000_000 {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func write(_ line: String) {
        let now = Date()
        queue.async {
            guard let data = "\(self.stamp.string(from: now)) \(line)\n".data(using: .utf8) else { return }
            try? self.handle?.write(contentsOf: data)
        }
    }
}

func statsLine(_ stats: StreamStats, _ capture: AudioCapture?) -> String {
    let diagnostics = capture?.takeDiagnostics()
    return String(
        format: "t=%3.0fs %4.0f kbit/s target=%d drop=%d blocked=%3.0fms gap=%3.0fms enc=%4.1fms backlog=%3.0fms cbgap=%3.0fms trimmed=%d",
        stats.seconds, stats.kbps, stats.targetKbps, stats.dropped, stats.blockedMs, stats.maxGapMs, stats.maxEncodeMs,
        diagnostics?.backlogMs ?? 0, diagnostics?.callbackGapMs ?? 0, capture?.trimmed ?? 0
    )
}
