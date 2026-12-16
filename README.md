# bluetooth-codec-probe

Shows that an ordinary macOS app can run its own A2DP signalling (AVDTP) to a
paired Bluetooth audio device on the built-in radio, with SIP on and no kext,
and lists the codecs the device advertises.

    swift build
    .build/debug/a2dp-probe                                # list paired devices
    .build/debug/a2dp-probe <address> --disconnect-first   # AVDTP discover + capabilities

`--disconnect-first` drops macOS's own audio connection to the device. Without
it the device refuses a second signalling channel while macOS is using it for
audio. Afterwards, reconnect the device from the Bluetooth menu.

The app that launches the probe (your terminal) needs Bluetooth permission in
System Settings → Privacy & Security → Bluetooth.

## How it works

The public IOBluetooth L2CAP API is broken on current macOS: it is a wrapper
over CoreBluetooth and closes the channel as soon as it opens. The probe
instead uses the private classes underneath, declared in
`Sources/BluetoothPrivate`:

- `CBClassicManager` – created on its own serial queue; `retrievePeerWithAddress:`
  wants a lowercase, colon-separated address.
- `CBClassicPeer` – `openL2CAPChannel:` plus `connectL2CAPCallback`. The callback
  must keep a strong reference to the `CBL2CAPChannel`, or it is released and
  closed immediately.
- The manager's client-side `tccApproved` flag is never set for a bare classic
  manager, so the probe sets it. `bluetoothd` still does its own permission check.

These are private APIs and can change in any macOS update.

Daemon-side detail for a failed open:

    log show --last 1m --predicate 'process == "bluetoothd" AND eventMessage CONTAINS "l2cap"'
