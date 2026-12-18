import AVFoundation
import SwiftUI

@main
struct InfiniteVoiceApp: App {
#if BUNDLED
    @StateObject private var companion = Companion.shared
    init() {
        Self.stayRunning()
        BannerReader.shared.start()
        DispatchQueue.main.async { Companion.shared.start() }
    }

    var body: some Scene {
        MenuBarExtra("InfiniteVoice", systemImage: "waveform", isInserted: $companion.visible) { ContentView() }
            .menuBarExtraStyle(.window)
    }
#else
    init() {
        Self.stayRunning()
        Bridge.shared.start()
        BannerReader.shared.start()
        // Tell the system our extension's voice list may have changed.
        AVSpeechSynthesisProviderVoice.updateSpeechVoices()
    }

    var body: some Scene {
        MenuBarExtra("InfiniteVoice", systemImage: "waveform") { ContentView() }
            .menuBarExtraStyle(.window)
    }
#endif

    /// A menu bar app has no windows, so macOS counts it as idle and quietly quits it after
    /// about half a minute ("Automatic Termination"), dropping every call it was reading.
    static func stayRunning() {
        ProcessInfo.processInfo.automaticTerminationSupportEnabled = false
        ProcessInfo.processInfo.disableAutomaticTermination("Reading Infinite Flight's banner")
        ProcessInfo.processInfo.disableSuddenTermination()
    }
}

struct ContentView: View {
    @State private var serverStatus = "Checking…"
    @State private var serverOK = false
    @State private var installed: [AVSpeechSynthesisVoice] = []
    @State private var selected = InfiniteVoices.all[0].identifier
    @State private var text = "Delta twelve thirty four, Kennedy tower, runway three one left, cleared for takeoff."
    @State private var synth = AVSpeechSynthesizer()
    @State private var speed = 1.0
    @State private var volume = 1.0
    @State private var previewing = false
    @AppStorage(BannerReader.enabledKey) private var bannerOn = true
    @AppStorage(BannerReader.atcVoiceKey) private var atcVoice = InfiniteVoices.all[0].speaker
    @AppStorage(BannerReader.myCallsignKey) private var myCallsign = ""
    @AppStorage(BannerReader.radioSoundKey) private var radioSound = true
    @AppStorage(BannerReader.myVoiceKey) private var myVoice = InfiniteVoices.all[1].speaker
    @State private var bannerStatus = BannerReader.shared.status
    @State private var bannerRecent: [BannerHistory.Entry] = []
    /// The full build includes the "Qwen" system voices extension; the standalone download doesn't.
#if BUNDLED
    @ObservedObject private var companion = Companion.shared
    private let systemVoices = false
#else
    private let systemVoices = InfiniteVoices.socketPath != nil
#endif

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Circle().fill(serverOK ? .green : .red).frame(width: 9, height: 9)
                Text(serverStatus).font(.callout)
                Spacer()
                Button("Recheck") { refresh() }
                Button("Quit") { NSApp.terminate(nil) }
            }

#if BUNDLED
            if let v = companion.updateVersion {
                HStack {
                    Text("InfiniteVoice \(v) is available").font(.callout)
                    Spacer()
                    Button(companion.updating ? "Updating…" : "Update") { companion.installUpdate() }
                        .disabled(companion.updating)
                }
            }
#endif
            if systemVoices {
                Text(Bridge.shared.running ? "Relay for the voice extension: running" : "Relay for the voice extension: failed to start")
                    .font(.callout).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Speak Infinite Flight's message banner", isOn: $bannerOn)
                Picker("Controller voice", selection: $atcVoice) {
                    ForEach(InfiniteVoices.all, id: \.speaker) { v in Text("\(v.name) — \(v.locale)").tag(v.speaker) }
                }
                Toggle("Radio sound (400 Hz – 3 kHz)", isOn: $radioSound)
                TextField("Your callsign", text: $myCallsign, prompt: Text("e.g. N123AB or Delta 2041"))
                Picker("Your voice", selection: $myVoice) {
                    ForEach(InfiniteVoices.all, id: \.speaker) { v in Text("\(v.name) — \(v.locale)").tag(v.speaker) }
                }
                Text(bannerOn ? "\(bannerStatus). Set ATC volume to 0 in Infinite Flight; each pilot gets their own voice."
                              : "Off. Infinite Flight speaks with the voices chosen in its own settings.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if bannerOn, !bannerRecent.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(bannerRecent.prefix(5), id: \.id) { e in
                            Text("… \(e.text)")
                                .font(.footnote).lineLimit(1).truncationMode(.tail)
                        }
                    }
                }
            }

            if systemVoices {
                Text("Voices registered with the system: \(installed.count) of \(InfiniteVoices.all.count)")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Picker("Voice", selection: $selected) {
                ForEach(InfiniteVoices.all, id: \.identifier) { v in
                    Text("\(v.name) — \(v.locale)").tag(v.identifier)
                }
            }

            TextField("Text", text: $text, axis: .vertical).lineLimit(2...4)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Speed")
                    Slider(value: $speed, in: 0.75...2.0, step: 0.05) { editing in if !editing { saveSettings(["speed": speed]) } }
                    Text(String(format: "%.2f×", speed)).monospacedDigit().frame(width: 48, alignment: .trailing)
                }
                GridRow {
                    Text("Volume")
                    Slider(value: $volume, in: 0...2, step: 0.05) { editing in if !editing { saveSettings(["volume": volume]) } }
                    Text("\(Int((volume * 100).rounded()))%").monospacedDigit().frame(width: 48, alignment: .trailing)
                }
            }
            Text("Speed and volume apply to Infinite Flight from its next line.")
                .font(.footnote).foregroundStyle(.secondary)

            HStack {
                Button(previewing ? "Loading…" : "Preview") { preview() }
                    .keyboardShortcut(.return)
                    .disabled(previewing)
                if systemVoices { Button("Speak through the system") { speak() } }
                Button("Stop") { synth.stopSpeaking(at: .immediate); Preview.shared.stop() }
            }

            if systemVoices {
            Text("To use in Infinite Flight: System Settings → Accessibility → Spoken Content → System voice → Manage Voices… → pick a Qwen voice for the language, or set it as the default voice for English.")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { refresh(); bannerStatus = BannerReader.shared.status }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            bannerStatus = BannerReader.shared.status
            bannerRecent = BannerReader.shared.history.recent
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in loadSettings() }
    }

    func loadSettings() {
        URLSession.shared.dataTask(with: InfiniteVoices.settingsURL) { data, _, _ in
            guard let j = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) else { return }
            DispatchQueue.main.async {
                speed = j["speed"] as? Double ?? 1.0
                volume = j["volume"] as? Double ?? 1.0
            }
        }.resume()
    }

    /// Saves only the setting that changed, so one slider can never reset the other.
    func saveSettings(_ change: [String: Double]) {
        var req = URLRequest(url: InfiniteVoices.settingsURL)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: change)
        URLSession.shared.dataTask(with: req).resume()
    }

    /// Plays the line the way Infinite Flight now does: straight from the server, with speed and volume.
    func preview() {
        guard let spec = InfiniteVoices.all.first(where: { $0.identifier == selected }) else { return }
        previewing = true
        var req = URLRequest(url: InfiniteVoices.speakURL)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text, "voice": spec.speaker])
        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                previewing = false
                if let data { Preview.shared.play(data, speed: speed, volume: volume) }
            }
        }.resume()
    }

    func refresh() {
        loadSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            installed = AVSpeechSynthesisVoice.speechVoices().filter { $0.identifier.contains("com.kyleboas.qwenvoice") }
        }
        URLSession.shared.dataTask(with: InfiniteVoices.healthURL) { data, _, err in
            let ok = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["ok"] as? Bool ?? false
            DispatchQueue.main.async {
                serverOK = ok
                serverStatus = ok ? "Qwen server running on port 8822" : "Qwen server not reachable (\(err?.localizedDescription ?? "no reply"))"
            }
        }.resume()
    }

    func speak() {
        let u = AVSpeechUtterance(string: text)
        // macOS prefixes extension voices with the extension's bundle id.
        u.voice = AVSpeechSynthesisVoice.speechVoices().first { $0.identifier.hasSuffix(selected) }
        synth.stopSpeaking(at: .immediate)
        synth.speak(u)
    }
}

/// Plays raw 24 kHz float32 audio from the server with the same speed and volume as the game.
final class Preview {
    static let shared = Preview()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let pace = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    private init() {
        engine.attach(player)
        engine.attach(pace)
        engine.connect(player, to: pace, format: format)
        engine.connect(pace, to: engine.mainMixerNode, format: format)
    }

    func play(_ data: Data, speed: Double, volume: Double) {
        let n = data.count / 4
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Float.self)
            let dst = buf.floatChannelData![0]
            for i in 0..<n { dst[i] = max(-1, min(1, src[i] * Float(volume))) }
        }
        stop()
        pace.rate = Float(speed)
        if !engine.isRunning { try? engine.start() }
        player.scheduleBuffer(buf)
        player.play()
    }

    func stop() { player.stop() }
}
