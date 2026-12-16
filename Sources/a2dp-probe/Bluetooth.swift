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
    guard let manager = BTPMakeClassicManager(DispatchQueue(label: "a2dp-probe.bluetooth")) else {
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

func openChannel(_ peer: CBClassicPeer) -> CBL2CAPChannel? {
    let answer = Locked<(done: Bool, channel: CBL2CAPChannel?)>((false, nil))
    peer.connectL2CAPCallback = { channel, _ in
        answer.set((true, channel))
    }
    peer.openL2CAPChannel(avdtpPSM)
    _ = wait(upTo: 10, until: { answer.get().done })
    let channel = answer.get().channel
    channel?.inputStream.open()
    channel?.outputStream.open()
    return channel
}
