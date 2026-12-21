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
    @State private var speed = 1.0
    @State private var volume = 1.0
    @AppStorage(BannerReader.enabledKey) private var bannerOn = true
    @AppStorage(BannerReader.atcVoiceKey) private var atcVoice = InfiniteVoices.all[0].speaker
    @AppStorage(BannerReader.myCallsignKey) private var myCallsign = ""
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
}
