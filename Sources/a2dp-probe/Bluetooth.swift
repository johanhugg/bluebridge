import BluetoothPrivate
import CoreBluetooth
import Foundation
import IOBluetooth

let avdtpPSM: UInt16 = 0x0019
let peerConnected = 2

func listDevices() {
    let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
    if devices.isEmpty {
        print("No paired devices found.")
    }
    for device in devices {
        let connected = device.isConnected() ? "connected" : "not connected"
        print("\(device.addressString ?? "?")  \(device.name ?? "(unnamed)")  [\(connected)]")
    }
}

func releaseSystemConnection(address: String) {
    let dashed = address.lowercased().replacingOccurrences(of: ":", with: "-")
    IOBluetoothDevice(addressString: dashed)?.closeConnection()
}

func makeManager() -> CBClassicManager {
    guard let manager = BTPMakeClassicManager(DispatchQueue(label: "a2dp-probe.bluetooth")) else {
        fail("CBClassicManager is not available on this macOS version.", code: 1)
    }
    guard wait(upTo: 5, until: { manager.state == .poweredOn }) else {
        fail("Bluetooth is not powered on or not permitted (state \(manager.state.rawValue)).", code: 1)
    }
    if !wait(upTo: 1, until: { BTPIsAuthorized(manager) }) {
        BTPMarkAuthorized(manager)
    }
    return manager
}

func findPeer(_ manager: CBClassicManager, address rawAddress: String) -> CBClassicPeer {
    let address = rawAddress.lowercased().replacingOccurrences(of: "-", with: ":")
    guard let peer = manager.retrievePeer(withAddress: address) else {
        fail("No known device with address \(address).", code: 1)
    }
    return peer
}

func openChannel(_ peer: CBClassicPeer) -> CBL2CAPChannel? {
    var opened: CBL2CAPChannel?
    var answered = false
    peer.connectL2CAPCallback = { channel, _ in
        DispatchQueue.main.async {
            opened = channel
            answered = true
        }
    }
    peer.openL2CAPChannel(avdtpPSM)
    _ = wait(upTo: 10, until: { answered })
    opened?.inputStream.open()
    opened?.outputStream.open()
    return opened
}
