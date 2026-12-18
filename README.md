# BlueBridge

Sends Mac audio to Bluetooth headphones with codecs macOS does not offer
itself: LDAC, aptX HD and aptX. It works with any paired headphones that
support one of them and picks the best one the device offers. Runs entirely in user space on the built-in radio: SIP stays
on and there is no kernel extension.

Two front ends share one engine:

- **BlueBridge**, a menu-bar app that guides setup and manages the connection.
- **bluebridge**, a command-line tool for probing codecs and testing.

Clone with `--recurse-submodules`: the encoders are Sony's open-source `libldac`
from AOSP (`Vendor/libldac`) and `libopenaptx` 0.2.0, LGPL 2.1 (`Vendor/libopenaptx`).

## BlueBridge (menu-bar app)

    brew install blackhole-2ch     # once, then restart the Mac
    ./scripts/build-app.sh
    open build/BlueBridge.app

Click the headphones icon in the menu bar. The popover shows a setup checklist
(virtual output installed, Bluetooth access, audio capture access), then a
headphones picker, codec, LDAC quality, sample rate and a Connect button.

While connected, anything the Mac plays to the "BlackHole 2ch" output goes to
the headphones. By default the app makes BlackHole the Mac's output
on connect and restores the previous output on disconnect. The Mac's volume
keys work, because they control BlackHole's level.

macOS labels the capture permission "Microphone"; the app only reads the
virtual output. The app is ad-hoc signed, so macOS asks for the permissions
again after every rebuild.

## bluebridge (command line)

    swift build
    .build/debug/bluebridge                                    # list paired devices
    .build/debug/bluebridge <address>                          # list the device's codecs
    .build/debug/bluebridge <address> --play-tone              # 5 s quiet 440 Hz tone
    .build/debug/bluebridge <address> --from-device BlackHole  # stream what plays to BlackHole
    .build/debug/bluebridge <address> --stream                 # stream all system audio (process tap)

Options: `--codec ldac|aptx-hd|aptx` (default: the best one offered),
`--quality hq|sq|mq` (LDAC ceiling, 990/660/330 kbit/s), `--rate 44100|48000|88200|96000`,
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
over CoreBluetooth and closes the channel as soon as it opens. BlueBridge
instead uses the private classes underneath, declared in
`Sources/BluetoothPrivate`:

- `CBClassicManager` – created on its own serial queue; `retrievePeerWithAddress:`
  wants a lowercase, colon-separated address.
- `CBClassicPeer` – `openL2CAPChannel:` plus `connectL2CAPCallback`. The callback
  must keep a strong reference to the `CBL2CAPChannel`, or it is released and
  closed immediately.
- The manager's client-side `tccApproved` flag is never set for a bare classic
  manager, so BlueBridge sets it. `bluetoothd` still does its own permission check.

- `connectL2CAPCallback` is `(CBL2CAPChannel *, NSInteger result)`, not an `NSError`.
- `bluetoothd` allows one channel per PSM per session (a second open returns
  0x70B). AVDTP needs two on PSM 0x19, signalling and media, so the media
  channel is opened from a second `CBClassicManager`.

These are private APIs and can change in any macOS update.

## Playback

After discovery the tool picks a codec (`Codec.swift`), sends SET_CONFIGURATION
for that endpoint, OPEN, opens the media channel, sends START, then sends
packets in real time and finishes with CLOSE.

| Codec | Sample rates | Bitrate | Packet |
|---|---|---|---|
| LDAC | 44.1, 48, 88.2, 96 kHz | 330 to 990 kbit/s, adaptive | RTP header, frame count byte, LDAC frames |
| aptX HD | 44.1, 48 kHz | 576 kbit/s at 48 kHz, fixed | RTP header, aptX HD codewords |
| aptX | 44.1, 48 kHz | 384 kbit/s at 48 kHz, fixed | aptX codewords, no header |

Each codec is an `AudioEncoder`; adding one means a `CodecKind` case, its
configuration bytes and an encoder class.

LDAC starts at 660 kbit/s and moves up after 15 calm seconds. When the link
stalls it steps down and stays off the failed bitrate for 1 to 30 minutes,
longer each time it fails again. While streaming, a small SDP connection every
5 s keeps the link out of sniff mode, which otherwise causes dropouts.

In `--stream` mode the capture clock paces the stream: a packet goes out as
soon as the tap has delivered enough audio for it. The stream sample rate follows
the tap's rate, which is the rate of the Mac's default output device.
The tap delivers nothing while no app is playing, so the stream simply pauses
then. Buffered capture audio is capped at 150 ms to keep latency bounded.

## Taking the device over

`cancelPeerConnection:` only releases connections the calling session made, so
it cannot drop macOS's own A2DP connection. `IOBluetoothDevice.closeConnection()`
does. The order matters: connect, release macOS audio, wait a second, then open
the AVDTP channel. Opening it while macOS's own AVDTP session is still up can
leave headphones unresponsive until they are power-cycled. A fully disconnected
device is first connected with `connectPeer:options:`, which brings up macOS
audio too, and is then taken over the same way.

## Skips and dropouts

Sitting close to the Mac does not rule out skips. They are usually a shortage
of airtime, not of signal: the Mac's one 2.4 GHz radio is shared between the
audio stream, Bluetooth LE and Wi-Fi scanning, and LDAC at 990 kbit/s needs
almost every transmit slot to succeed first time. When something else borrows
the radio, packets queue up and the headphones run out of audio.

What you may notice:

- **A short hitch when LDAC changes bitrate.** The hitch is the stall that
  made BlueBridge step down, not the change itself.
- **A burst of skips lasting a few seconds**, on any codec.

The "skips" figure in the app counts only audio BlueBridge had to discard.
Packets that arrived late are not counted, so a hitch can be audible while the
figure stays at 0.

Things that have caused stalls during development:

| Cause | How to recognise it | Remedy |
|---|---|---|
| Wi-Fi scanning | Bursts of skips, often repeating every 15 to 30 s | Close the Wi-Fi menu and System Settings → Wi-Fi; quit apps that keep asking for your location |
| Continuity (Handoff, iPhone nearby) | Isolated hitches at 990 kbit/s | Turn off Handoff in System Settings → General → AirDrop & Handoff, or Bluetooth on the phone, to test |
| 990 kbit/s is more than the link can hold | LDAC keeps climbing to 990 and falling back | Set LDAC quality to "Standard (up to 660 kbit/s)" or "Most stable (330 kbit/s)" |
| Other 2.4 GHz noise | Skips that depend on where you sit | Move USB 3 hubs and drives away from the Mac; put the Mac's Wi-Fi on 5 GHz |

aptX and aptX HD have a fixed bitrate and cannot step down, so a stall always
costs audio. LDAC can step down as far as 330 kbit/s, below aptX's 384.

To see what happened, read `~/Library/Logs/BlueBridge.log` (the command-line
tool prints the same lines with `--debug`). There is one line per second:

    t=238s  187 kbit/s target=384 drop=205 blocked=1145ms gap= 61ms enc= 0.1ms backlog=159ms cbgap= 11ms trimmed=64

- `blocked`: time spent waiting for the radio to accept packets. Near 0 is
  healthy. Tens of milliseconds can be audible; a second or more means the
  link stalled.
- `target`: the bitrate the encoder is set to. A change here is LDAC stepping
  up or down.
- `drop` and `trimmed`: packets and buffered audio discarded so far. Their sum
  is the app's "skips" figure.
- `enc` and `cbgap`: encoding time and the longest gap between capture
  callbacks. If these stay low (about 0.1 ms and 11 ms) the Mac is keeping up
  and the problem is on the radio.

To check whether Wi-Fi scans line up with the stalls:

    log show --last 5m --predicate 'process == "airportd" AND eventMessage CONTAINS[c] "scan"'

## Not done

- A virtual output with its own name (it shows up as "BlackHole 2ch").
- AVRCP: the headphones' play/pause and volume gestures are not handled.
- Reconnecting automatically.
- SBC and AAC, which macOS already provides.
- Nothing stops macOS from reconnecting its own audio to the device mid-stream.

Daemon-side detail for a failed open:

    log show --last 1m --predicate 'process == "bluetoothd" AND eventMessage CONTAINS "l2cap"'

## License

BlueBridge is free software, licensed under the GNU General Public License,
version 3 or (at your option) any later version. See [LICENSE](LICENSE).

The vendored codecs keep their own licenses: `Vendor/libldac` is Apache-2.0 and
`Vendor/libopenaptx` is LGPL-2.1-or-later.
