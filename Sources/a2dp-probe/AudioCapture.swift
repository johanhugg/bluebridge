import AudioToolbox
import CoreAudio
import Foundation
import ldac

final class AudioCapture: PcmSource {
    private(set) var sampleRate = 0
    private(set) var peak: Float = 0
    private(set) var trimmed = 0
    private var backlogHigh = 0
    private var callbackGapHigh = 0.0
    private var lastCallback = Date()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var ownsDevice = false
    private var previousOutput: AudioObjectID?
    private let condition = NSCondition()
    private var samples: [Float] = []
    private let gain: Float
    private let seconds: Double?
    private var deadline: Date?
    private var started = false
    private(set) var lastError = ""

    private init(gain: Float, seconds: Double?) {
        self.gain = gain
        self.seconds = seconds
    }

    static func systemTap(gain: Float, seconds: Double?) throws -> AudioCapture {
        let capture = AudioCapture(gain: gain, seconds: seconds)
        guard capture.startTap() else { throw BridgeError(message: capture.lastError, code: 4) }
        return capture
    }

    static func inputDevice(named name: String, rate: Int?, makeDefaultOutput: Bool, gain: Float, seconds: Double?) throws -> AudioCapture {
        let capture = AudioCapture(gain: gain, seconds: seconds)
        guard capture.startDevice(named: name, rate: rate, makeDefaultOutput: makeDefaultOutput) else {
            throw BridgeError(message: capture.lastError, code: 4)
        }
        return capture
    }

    static func deviceExists(named name: String) -> Bool {
        device(named: name) != nil
    }

    private func startDevice(named name: String, rate: Int?, makeDefaultOutput: Bool) -> Bool {
        guard let device = AudioCapture.device(named: name) else {
            lastError = "No audio device with \"\(name)\" in its name."
            return false
        }
        deviceID = device

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var nominal = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &nominal)
        if let rate, Int(nominal) != rate {
            var wanted = Float64(rate)
            let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &wanted)
            if status != noErr {
                lastError = "Could not set \(name) to \(rate) Hz: \(status)"
                return false
            }
            Thread.sleep(forTimeInterval: 0.5)
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &nominal)
        }
        sampleRate = Int(nominal)

        if makeDefaultOutput {
            previousOutput = AudioCapture.currentOutput()
            AudioCapture.setDefaultOutput(deviceID)
        }
        return startIO()
    }

    private func startTap() -> Bool {
        guard let outputUID = AudioCapture.defaultOutputUID() else {
            lastError = "No default output device."
            return false
        }

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else {
            lastError = "Could not create the system audio tap: \(status)"
            return false
        }
        tapID = tap

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        status = AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &format)
        guard status == noErr else {
            lastError = "Could not read the tap format: \(status)"
            stop()
            return false
        }
        sampleRate = Int(format.mSampleRate)

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "a2dp-probe",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard status == noErr else {
            lastError = "Could not create the capture device: \(status)"
            stop()
            return false
        }
        deviceID = device
        ownsDevice = true
        return startIO()
    }

    private func startIO() -> Bool {
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, DispatchQueue(label: "a2dp-probe.capture", qos: .userInteractive)) { [weak self] _, input, _, _, _ in
            self?.receive(input)
        }
        if status == noErr {
            status = AudioDeviceStart(deviceID, procID)
        }
        guard status == noErr else {
            lastError = "Could not start capturing: \(status)"
            stop()
            return false
        }
        return true
    }

    func stop() {
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        procID = nil
        if let previousOutput {
            AudioCapture.setDefaultOutput(previousOutput)
        }
        previousOutput = nil
        if ownsDevice, deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
        }
        deviceID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    func takeDiagnostics() -> (backlogMs: Double, callbackGapMs: Double) {
        condition.lock()
        defer { condition.unlock() }
        let result = (Double(backlogHigh) / 2 / Double(max(sampleRate, 1)) * 1000, callbackGapHigh * 1000)
        backlogHigh = 0
        callbackGapHigh = 0
        return result
    }

    func next() -> [Int32]? {
        let needed = Int(LDACBT_ENC_LSU) * 2
        condition.lock()
        defer { condition.unlock() }
        if !started {
            started = true
            samples.removeAll()
            trimmed = 0
            deadline = seconds.map { Date().addingTimeInterval($0) }
        }
        if let deadline, Date() > deadline { return nil }
        while samples.count < needed {
            if stopRequested { return nil }
            if let deadline, Date() > deadline { return nil }
            _ = condition.wait(until: Date().addingTimeInterval(0.25))
        }
        let chunk = samples.prefix(needed).map { sample -> Int32 in
            let scaled = max(-1, min(1, sample * gain))
            return Int32(Double(scaled) * Double(Int32.max))
        }
        samples.removeFirst(needed)
        return chunk
    }

    private func receive(_ input: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, let firstData = first.mData else { return }
        let left = firstData.assumingMemoryBound(to: Float.self)
        var incoming: [Float]
        if first.mNumberChannels >= 2 {
            let channels = Int(first.mNumberChannels)
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size / channels
            incoming = [Float](repeating: 0, count: frames * 2)
            for frame in 0..<frames {
                incoming[frame * 2] = left[frame * channels]
                incoming[frame * 2 + 1] = left[frame * channels + 1]
            }
        } else {
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) ?? left : left
            incoming = [Float](repeating: 0, count: frames * 2)
            for frame in 0..<frames {
                incoming[frame * 2] = left[frame]
                incoming[frame * 2 + 1] = right[frame]
            }
        }
        let loudest = incoming.reduce(Float(0)) { max($0, abs($1)) }

        condition.lock()
        peak = max(peak, loudest)
        callbackGapHigh = max(callbackGapHigh, Date().timeIntervalSince(lastCallback))
        lastCallback = Date()
        samples += incoming
        backlogHigh = max(backlogHigh, samples.count)
        let limit = sampleRate * 2 * 150 / 1000
        if samples.count > limit {
            let keep = sampleRate * 2 * 50 / 1000
            samples.removeFirst(samples.count - keep)
            trimmed += 1
        }
        condition.signal()
        condition.unlock()
    }

    private static func defaultOutputUID() -> String? {
        var device = currentOutput()
        let patience = Date().addingTimeInterval(5)
        while let candidate = device, transport(of: candidate) == kAudioDeviceTransportTypeBluetooth, Date() < patience {
            Thread.sleep(forTimeInterval: 0.2)
            device = currentOutput()
        }
        guard let device else { return nil }

        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    private static func currentOutput() -> AudioObjectID? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return nil }
        return device == kAudioObjectUnknown ? nil : device
    }

    private static func transport(of device: AudioObjectID) -> UInt32 {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        return transport
    }

    private static func setDefaultOutput(_ device: AudioObjectID) {
        var target = device
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &target)
    }

    private static func device(named name: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return nil }

        return devices.first { device in
            var label: Unmanaged<CFString>?
            var labelSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &labelSize, &label) == noErr else { return false }
            let text = label?.takeRetainedValue() as String? ?? ""
            return text.localizedCaseInsensitiveContains(name)
        }
    }
}
