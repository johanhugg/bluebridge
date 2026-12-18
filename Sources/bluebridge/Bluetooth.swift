import BluetoothPrivate
import CoreBluetooth
import Foundation
import IOBluetooth

let avdtpPSM: UInt16 = 0x0019
let peerConnected = 2

struct PairedDevice: Identifiable, Hashable {
    let address: String
    let name: String
    let connected: Bool
    let isAudio: Bool

    var id: String { address }
}

func pairedDevices() -> [PairedDevice] {
    let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
    return devices.compactMap { device in
        guard let address = device.addressString else { return nil }
        return PairedDevice(
            address: address,
            name: device.name ?? "(unnamed)",
            connected: device.isConnected(),
            isAudio: device.deviceClassMajor == kBluetoothDeviceClassMajorAudio
        )
    }
}

func releaseSystemConnection(address: String) {
    let dashed = address.lowercased().replacingOccurrences(of: ":", with: "-")
    let release = { _ = IOBluetoothDevice(addressString: dashed)?.closeConnection() }
    if Thread.isMainThread {
        release()
    } else {
        DispatchQueue.main.sync(execute: release)
    }
}

func makeManager() throws -> CBClassicManager {
    guard let manager = BTPMakeClassicManager(DispatchQueue(label: "bluebridge.bluetooth")) else {
        throw BridgeError(message: "CBClassicManager is not available on this macOS version.", code: 1)
    }
    guard wait(upTo: 5, until: { manager.state == .poweredOn }) else {
        throw BridgeError(message: "Bluetooth is off or not permitted for this app.", code: 1)
    }
    if !wait(upTo: 1, until: { BTPIsAuthorized(manager) }) {
        BTPMarkAuthorized(manager)
    }
    return manager
}

func findPeer(_ manager: CBClassicManager, address rawAddress: String) throws -> CBClassicPeer {
    let address = rawAddress.lowercased().replacingOccurrences(of: "-", with: ":")
    guard let peer = manager.retrievePeer(withAddress: address) else {
        throw BridgeError(message: "No known device with address \(address).", code: 1)
    }
    return peer
}

let channelAlreadyPending = 0x18

final class ChannelOpener {
    private let peer: CBClassicPeer
    private let psm: UInt16
    private let state = Locked<(results: [Int], channel: CBL2CAPChannel?)>(([], nil))
    private let trace = ProcessInfo.processInfo.environment["BLUEBRIDGE_TRACE"] != nil
    private lazy var callback: (CBL2CAPChannel?, Int) -> Void = { [state] channel, result in
        var current = state.get()
        current.results.append(result)
        if let channel { current.channel = channel }
        state.set(current)
    }

    init(_ peer: CBClassicPeer, psm: UInt16 = avdtpPSM) {
        self.peer = peer
        self.psm = psm
    }

    func attempt(timeout: TimeInterval) -> CBL2CAPChannel? {
        var current = state.get()
        current.results = []
        state.set(current)
        peer.connectL2CAPCallback = callback
        if current.channel == nil { peer.openL2CAPChannel(psm) }
        let started = Date()
        var lastConnected = Date()
        while Date().timeIntervalSince(started) < timeout, !stopRequested {
            let now = state.get()
            if now.channel != nil { break }
            if now.results.contains(where: { $0 != channelAlreadyPending }) { break }
            if peer.connectL2CAPCallback == nil { peer.connectL2CAPCallback = callback }
            if peer.state() == peerConnected { lastConnected = Date() }
            if Date().timeIntervalSince(lastConnected) > 2 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let channel = state.get().channel
        if trace {
            let results = state.get().results.map { String(format: "0x%X", $0) }.joined(separator: ",")
            print(String(format: "  open psm %d: %@ after %.1fs [%@]", psm, channel == nil ? "failed" : "ok", Date().timeIntervalSince(started), results))
        }
        channel?.inputStream.open()
        channel?.outputStream.open()
        return channel
    }

    func discard() {
        let channel = state.get().channel
        channel?.inputStream.close()
        channel?.outputStream.close()
        state.set(([], nil))
    }
}

func openChannel(_ peer: CBClassicPeer, psm: UInt16 = avdtpPSM, timeout: TimeInterval = 6) -> CBL2CAPChannel? {
    ChannelOpener(peer, psm: psm).attempt(timeout: timeout)
}

func systemHasConnection(address: String) -> Bool {
    let dashed = address.lowercased().replacingOccurrences(of: ":", with: "-")
    return IOBluetoothDevice(addressString: dashed)?.isConnected() ?? false
}

final class LinkKeepAlive {
    private let lock = NSLock()
    private var running = true

    init(address: String, interval: TimeInterval = 5) {
        Thread.detachNewThread { [self] in
            guard let manager = try? makeManager(), let peer = try? findPeer(manager, address: address) else { return }
            while isRunning() {
                _ = openChannel(peer, psm: 0x0001, timeout: 2)
                peer.connectL2CAPCallback = nil
                var slept = 0.0
                while slept < interval, isRunning() {
                    Thread.sleep(forTimeInterval: 0.25)
                    slept += 0.25
                }
            }
        }
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }
}
