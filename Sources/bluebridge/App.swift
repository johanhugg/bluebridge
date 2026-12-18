import AppKit
import AVFoundation
import CoreBluetooth
import SwiftUI

let virtualDeviceName = "BlackHole"

final class BridgeModel: ObservableObject {
    @Published var devices: [PairedDevice] = []
    @Published var selectedAddress: String = UserDefaults.standard.string(forKey: "address") ?? "" {
        didSet { UserDefaults.standard.set(selectedAddress, forKey: "address") }
    }
    @Published var quality: BridgeQuality = BridgeQuality(rawValue: UserDefaults.standard.string(forKey: "quality") ?? "") ?? .hq {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "quality") }
    }
    @Published var codec: String = UserDefaults.standard.string(forKey: "codec") ?? "" {
        didSet { UserDefaults.standard.set(codec, forKey: "codec") }
    }
    @Published var sampleRate: Int = UserDefaults.standard.object(forKey: "rate") as? Int ?? 48000 {
        didSet { UserDefaults.standard.set(sampleRate, forKey: "rate") }
    }
    @Published var switchOutput: Bool = UserDefaults.standard.object(forKey: "switchOutput") as? Bool ?? true {
        didSet { UserDefaults.standard.set(switchOutput, forKey: "switchOutput") }
    }
    @Published var running = false
    @Published var status = "Not connected"
    @Published var detail = ""
    @Published var failure = ""
    @Published var codecs: [String] = []
    @Published var driverInstalled = false
    @Published var bluetoothAllowed = false
    @Published var audioAllowed = false

    var onRunningChanged: (Bool) -> Void = { _ in }
    private var permissionProbe: CBCentralManager?

    var ready: Bool { driverInstalled && bluetoothAllowed && audioAllowed && !selectedAddress.isEmpty }

    func refresh() {
        devices = pairedDevices().filter { $0.isAudio }
        if selectedAddress.isEmpty || !devices.contains(where: { $0.address == selectedAddress }) {
            selectedAddress = devices.first?.address ?? ""
        }
        driverInstalled = AudioCapture.deviceExists(named: virtualDeviceName)
        bluetoothAllowed = CBCentralManager.authorization == .allowedAlways
        audioAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func requestBluetooth() {
        permissionProbe = CBCentralManager(delegate: nil, queue: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refresh() }
        if CBCentralManager.authorization == .denied {
            openSettings("Privacy_Bluetooth")
        }
    }

    func requestAudio() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            openSettings("Privacy_Microphone")
            return
        }
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            DispatchQueue.main.async { self.refresh() }
        }
    }

    func copyInstallCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("brew install blackhole-2ch", forType: .string)
    }

    func start() {
        guard !running, ready else { return }
        running = true
        failure = ""
        detail = ""
        status = "Connecting…"
        onRunningChanged(true)

        var options = BridgeOptions(address: selectedAddress, codec: CodecKind(rawValue: codec), quality: quality)
        options.source = .device(name: virtualDeviceName, rate: sampleRate, makeDefaultOutput: switchOutput, gain: 1)
        let engine = BridgeEngine()
        engine.onPhase = { [weak self] phase in
            DispatchQueue.main.async { self?.show(phase) }
        }
        engine.onEndpoints = { [weak self] endpoints in
            let names = endpoints.compactMap { $0.codecInfo }.map { describeCodec($0).components(separatedBy: "  ").first ?? "" }
            DispatchQueue.main.async { self?.codecs = names }
        }
        engine.log = { FileLog.shared.write($0) }
        engine.onStats = { [weak self] stats, capture in
            let trimmed = capture?.trimmed ?? 0
            FileLog.shared.write(statsLine(stats, capture))
            DispatchQueue.main.async {
                self?.detail = String(format: "%d kbit/s · %d skips", stats.targetKbps, trimmed + stats.dropped)
            }
        }

        Thread.detachNewThread { [weak self] in
            var message = ""
            do {
                try engine.run(options)
            } catch let error as BridgeError {
                message = error.message
            } catch {
                message = "\(error)"
            }
            FileLog.shared.write(message.isEmpty ? "Disconnected." : "Stopped: \(message)")
            DispatchQueue.main.async {
                guard let self else { return }
                self.running = false
                self.status = "Not connected"
                self.detail = ""
                self.failure = message
                self.onRunningChanged(false)
                self.refresh()
            }
        }
    }

    func stop() {
        stopRequested = true
        status = "Disconnecting…"
    }

    private func show(_ phase: BridgePhase) {
        switch phase {
        case .connecting: status = "Connecting…"
        case .takingOver: status = "Taking over from macOS audio…"
        case .discovering: status = "Reading supported codecs…"
        case .configuring: status = "Setting up the stream…"
        case let .streaming(codec, rate): status = "Streaming \(codec) · \(rate / 1000) kHz"
        case .finished: status = "Not connected"
        }
    }

    private func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct SetupRow: View {
    let done: Bool
    let title: String
    let help: String
    let action: String
    let perform: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: done ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(done ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout)
                if !done {
                    Text(help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if !done {
                Button(action, action: perform).controlSize(.small)
            }
        }
    }
}

struct BridgeView: View {
    @ObservedObject var model: BridgeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "headphones")
                Text("BlueBridge").font(.headline)
                Spacer()
                Circle().fill(model.running ? Color.green : Color.secondary.opacity(0.4)).frame(width: 8, height: 8)
            }

            if !(model.driverInstalled && model.bluetoothAllowed && model.audioAllowed) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Setup").font(.subheadline).foregroundStyle(.secondary)
                    SetupRow(
                        done: model.driverInstalled, title: "Virtual audio output",
                        help: "Install BlackHole 2ch: run “brew install blackhole-2ch” in Terminal, then restart the Mac.",
                        action: "Copy command", perform: model.copyInstallCommand
                    )
                    SetupRow(
                        done: model.bluetoothAllowed, title: "Bluetooth access",
                        help: "Needed to talk to the headphones.",
                        action: "Allow", perform: model.requestBluetooth
                    )
                    SetupRow(
                        done: model.audioAllowed, title: "Audio capture access",
                        help: "macOS calls this Microphone access. It is only used to read what the Mac plays into the virtual output.",
                        action: "Allow", perform: model.requestAudio
                    )
                }
                Divider()
            }

            Picker("Headphones", selection: $model.selectedAddress) {
                if model.devices.isEmpty {
                    Text("No paired audio devices").tag("")
                }
                ForEach(model.devices) { device in
                    Text(device.name).tag(device.address)
                }
            }
            .disabled(model.running)

            Picker("Codec", selection: $model.codec) {
                Text("Automatic (best available)").tag("")
                ForEach(CodecKind.allCases) { kind in
                    Text(kind.name).tag(kind.rawValue)
                }
            }
            .disabled(model.running)

            Picker("LDAC quality", selection: $model.quality) {
                ForEach(BridgeQuality.allCases) { quality in
                    Text(quality.label).tag(quality)
                }
            }
            .disabled(model.running)

            Picker("Sample rate", selection: $model.sampleRate) {
                Text("44.1 kHz").tag(44100)
                Text("48 kHz").tag(48000)
                Text("96 kHz").tag(96000)
            }
            .disabled(model.running)

            Toggle("Make it the Mac's sound output while connected", isOn: $model.switchOutput)
                .disabled(model.running)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text(model.status).font(.callout.weight(.medium))
                if !model.detail.isEmpty {
                    Text(model.detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if !model.codecs.isEmpty {
                    Text("Headphones support: " + model.codecs.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !model.failure.isEmpty {
                    Text(model.failure).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if model.running, !model.switchOutput {
                    Text("Choose “BlackHole 2ch” as output in the Sound menu to hear audio.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Button(model.running ? "Disconnect" : "Connect") {
                    model.running ? model.stop() : model.start()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.running && !model.ready)
                Spacer()
                Button("Refresh") { model.refresh() }.disabled(model.running)
                Button("Quit") {
                    model.stop()
                    DispatchQueue.main.asyncAfter(deadline: .now() + (model.running ? 1.5 : 0)) { NSApp.terminate(nil) }
                }
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear { model.refresh() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = BridgeModel()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "headphones", accessibilityDescription: "BlueBridge")
        item.button?.action = #selector(toggle)
        item.button?.target = self
        statusItem = item

        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: BridgeView(model: model))
        model.onRunningChanged = { [weak self] running in
            let symbol = running ? "headphones.circle.fill" : "headphones"
            self?.statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "BlueBridge")
        }
        model.refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.toggle() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopRequested = true
    }

    @objc private func toggle() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

func runApp() -> Never {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
    exit(0)
}
