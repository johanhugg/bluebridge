# bluetooth-codec-probe

Shows that an ordinary macOS app can run its own A2DP signalling (AVDTP) to a
paired Bluetooth audio device on the built-in radio, with SIP on and no kext,
and lists the codecs the device advertises.

    swift build
    .build/debug/a2dp-probe                                # list paired devices
    .build/debug/a2dp-probe <address> --disconnect-first   # AVDTP discover + capabilities
    .build/debug/a2dp-probe <address> --disconnect-first --play-ldac
                                                           # 5 s quiet 440 Hz tone over LDAC

    .build/debug/a2dp-probe <address> --disconnect-first --stream
                                                           # send all Mac audio over LDAC until Ctrl-C

`--stream` captures system audio with a Core Audio process tap (macOS 14.2+,
no virtual audio driver) and mutes the Mac's own output while it runs. The
launching app needs "System Audio Recording" permission. `--volume` is a
software gain (default 0.3); the headphones' own volume buttons still work.

`--play-ldac` options: `--quality hq|sq|mq` (990/660/330 kbit/s, default sq),
`--rate 44100|48000|88200|96000`, `--seconds N`, `--volume 0..1` (default 0.05).

Clone with `--recurse-submodules`: the LDAC encoder is Sony's open-source
`libldac` from AOSP, in `Vendor/libldac`.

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

Not done: AVRCP volume, reconnect handling, adaptive bitrate, and nothing stops
macOS from reconnecting its own audio to the device mid-stream.

Daemon-side detail for a failed open:

    log show --last 1m --predicate 'process == "bluetoothd" AND eventMessage CONTAINS "l2cap"'
