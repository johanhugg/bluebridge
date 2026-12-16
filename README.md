# bluetooth-codec-probe

Sends Mac audio to Bluetooth headphones with the LDAC codec, which macOS does
not offer itself. Runs entirely in user space on the built-in radio: SIP stays
on and there is no kernel extension.

Two front ends share one engine:

- **LDAC Bridge**, a menu-bar app that guides setup and manages the connection.
- **a2dp-probe**, a command-line tool for probing codecs and testing.

Clone with `--recurse-submodules`: the encoder is Sony's open-source `libldac`
from AOSP, in `Vendor/libldac`.

## LDAC Bridge (menu-bar app)

    brew install blackhole-2ch     # once, then restart the Mac
    ./scripts/build-app.sh
    open "build/LDAC Bridge.app"

Click the headphones icon in the menu bar. The popover shows a setup checklist
(virtual output installed, Bluetooth access, audio capture access), then a
headphones picker, quality, sample rate and a Connect button.

While connected, anything the Mac plays to the "BlackHole 2ch" output goes to
the headphones over LDAC. By default the app makes BlackHole the Mac's output
on connect and restores the previous output on disconnect. The Mac's volume
keys work, because they control BlackHole's level.

macOS labels the capture permission "Microphone"; the app only reads the
virtual output. The app is ad-hoc signed, so macOS asks for the permissions
again after every rebuild.

## a2dp-probe (command line)

    swift build
    .build/debug/a2dp-probe                                    # list paired devices
    .build/debug/a2dp-probe <address>                          # list the device's codecs
    .build/debug/a2dp-probe <address> --play-ldac              # 5 s quiet 440 Hz tone
    .build/debug/a2dp-probe <address> --from-device BlackHole  # stream what plays to BlackHole
    .build/debug/a2dp-probe <address> --stream                 # stream all system audio (process tap)

Options: `--quality hq|sq|mq` (990/660/330 kbit/s), `--rate 44100|48000|88200|96000`,
`--seconds N`, `--volume 0..1`, `--set-default` (make the capture device the
Mac's output while streaming), `--disconnect-first` (skip the first attempt and
take the device from macOS straight away).

If macOS is using the device for audio, the tool disconnects it and takes
over. Afterwards, reconnect the device from the Bluetooth menu to return it to
normal macOS audio.

The app that launches the tool (your terminal) needs Bluetooth permission, and
Microphone or System Audio Recording permission for the capture modes.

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

- `connectL2CAPCallback` is `(CBL2CAPChannel *, NSInteger result)`, not an `NSError`.
- `bluetoothd` allows one channel per PSM per session (a second open returns
  0x70B). AVDTP needs two on PSM 0x19, signalling and media, so the media
  channel is opened from a second `CBClassicManager`.

These are private APIs and can change in any macOS update.

## LDAC playback

After discovery the probe sends SET_CONFIGURATION for the LDAC endpoint, OPEN,
opens the media channel, sends START, then paces RTP packets (12-byte RTP
header, one byte frame count, LDAC frames) in real time and finishes with CLOSE.

In `--stream` mode the capture clock paces the stream: a packet goes out as
soon as the tap has delivered enough audio for it. The LDAC sample rate follows
the tap's rate, which is the rate of the Mac's default output device.
The tap delivers nothing while no app is playing, so the stream simply pauses
then. Buffered capture audio is capped at 150 ms to keep latency bounded.

## Taking the device over

`cancelPeerConnection:` only releases connections the calling session made, so
it cannot drop macOS's own A2DP connection. `IOBluetoothDevice.closeConnection()`
does; the AVDTP channel is then opened while the link is still up, with retries.
A fully disconnected device is first connected with `connectPeer:options:`,
which brings up macOS audio too, and is then taken over the same way.

## Not done

- A virtual output with its own name (it shows up as "BlackHole 2ch").
- AVRCP: the headphones' play/pause and volume gestures are not handled.
- Reconnecting automatically, and adaptive bitrate when the link gets weak.
- Nothing stops macOS from reconnecting its own audio to the device mid-stream.

Daemon-side detail for a failed open:

    log show --last 1m --predicate 'process == "bluetoothd" AND eventMessage CONTAINS "l2cap"'
