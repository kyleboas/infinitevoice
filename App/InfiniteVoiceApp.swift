import AVFoundation
import SwiftUI

@main
struct InfiniteVoiceApp: App {
#if BUNDLED
    @StateObject private var companion = Companion.shared
    init() {
        TextReader.buildModelIfAsked()
        Self.stayRunning()
        BannerReader.shared.start()
        DispatchQueue.main.async { RadioPanel.shared.start() }
        DispatchQueue.main.async { Companion.shared.start() }
    }

    var body: some Scene {
        MenuBarExtra("InfiniteVoice", systemImage: "waveform", isInserted: $companion.visible) { ContentView() }
            .menuBarExtraStyle(.window)
    }
#else
    init() {
        TextReader.buildModelIfAsked()
        Self.stayRunning()
        Bridge.shared.start()
        BannerReader.shared.start()
        DispatchQueue.main.async { RadioPanel.shared.start() }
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

/// The voice models the server can use (MODELS in server/server.py).
enum VoiceModel: String, CaseIterable {
    case pocket, qwen
    var name: String { self == .pocket ? "Pocket TTS (faster)" : "Qwen3-TTS (slower)" }
}

struct ContentView: View {
    @State private var serverOK: Bool?   // nil until the first check answers
    @State private var speed = 1.0
    @State private var volume = 1.0
    @State private var model = VoiceModel.pocket.rawValue
    @State private var switching = ""    // what the server is waiting for while it changes model
    @State private var modelError = ""
    @State private var previewing: String?   // the voice being fetched
    @AppStorage(BannerReader.enabledKey) private var bannerOn = true
    @AppStorage(RadioSound.Style.key) private var radioStyle = RadioSound.Style.standard
    @AppStorage(UnicomTraffic.Level.key) private var unicomTraffic = UnicomTraffic.Level.off
    @AppStorage(BannerReader.myVoiceKey) private var myVoice = InfiniteVoices.all[1].speaker
    @State private var bannerStatus = BannerReader.shared.status
    @State private var bannerRecent: [BannerHistory.Entry] = []
#if BUNDLED
    @ObservedObject private var companion = Companion.shared
#endif

    /// The one status line: whatever is stopping calls from being spoken, or what is being read.
    private var status: (text: String, color: Color) {
        if !bannerOn { return ("Off", .secondary) }
        if serverOK == false { return ("Voice server isn't running", .red) }
        if bannerStatus.hasPrefix("Needs") { return (bannerStatus, .red) }
        if serverOK == nil { return ("Checking…", .secondary) }
        return (bannerStatus, bannerStatus.hasPrefix("Reading") ? .green : .orange)
    }

    private var modelNote: (text: String, color: Color)? {
        if !switching.isEmpty { return (switching, .secondary) }
        return modelError.isEmpty ? nil : (modelError, .red)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: $bannerOn) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("InfiniteVoice").font(.headline)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Circle().fill(status.color).frame(width: 7, height: 7)
                        Text(status.text).font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)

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

            if bannerOn, !bannerRecent.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(bannerRecent.prefix(5), id: \.id) { e in
                        Text("… \(e.text)")
                            .font(.footnote).lineLimit(1).truncationMode(.tail)
                    }
                }
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Your voice")
                    HStack(spacing: 10) {
                        voicePicker("Your voice", $myVoice)
                        previewButton(myVoice)
                    }
                }
                GridRow {
                    Text("Model")
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("Model", selection: Binding(get: { model }, set: { model = $0; saveSettings(["model": $0]) })) {
                            ForEach(VoiceModel.allCases, id: \.rawValue) { m in Text(m.name).tag(m.rawValue) }
                        }
                        .labelsHidden()
                        .disabled(serverOK != true)
                        if let note = modelNote {
                            Text(note.text).font(.footnote).foregroundStyle(note.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("Speed")
                    HStack(spacing: 10) {
                        Slider(value: $speed, in: 0.75...2.0) { editing in
                            if !editing { speed = Self.snapped(speed); saveSettings(["speed": speed]) }
                        }
                        Text(String(format: "%.2f×", Self.snapped(speed))).monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }
                GridRow {
                    Text("Volume")
                    HStack(spacing: 10) {
                        Slider(value: $volume, in: 0...2) { editing in
                            if !editing { volume = Self.snapped(volume); saveSettings(["volume": volume]) }
                        }
                        Text("\(Int((Self.snapped(volume) * 100).rounded()))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }
                GridRow {
                    Text("Radio sound")
                    Picker("Radio sound", selection: $radioStyle) {
                        ForEach(RadioSound.Style.allCases, id: \.self) { s in Text(s.name).tag(s) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("Unicom traffic")
                    Picker("Unicom traffic", selection: $unicomTraffic) {
                        ForEach(UnicomTraffic.Level.allCases, id: \.self) { l in Text(l.name).tag(l) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("Made-up pilots on Unicom. You only hear them; they aren't in the game.")
                }
            }

            if bannerOn {
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("AI controller")
                        Text("Vectors, landing and taxi").font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open  \(RadioPanel.shortcut)") { RadioPanel.shared.open() }
                }
            }

            HStack {
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(16)
        .frame(width: 340)
        .onAppear { refresh(); bannerStatus = BannerReader.shared.status }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            bannerStatus = BannerReader.shared.status
            bannerRecent = BannerReader.shared.history.recent
            if serverOK != true { refresh() }   // still starting: keep checking until it answers
            else if !switching.isEmpty { loadSettings(sliders: false) }   // until the new model is ready
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
    }

    /// Speed and volume move in steps of 0.05. (A stepped slider would draw a row of tick marks.)
    static func snapped(_ v: Double) -> Double { (v * 20).rounded() / 20 }

    func voicePicker(_ label: String, _ voice: Binding<String>) -> some View {
        Picker(label, selection: voice) {
            ForEach(InfiniteVoices.all, id: \.speaker) { v in Text(v.name).tag(v.speaker) }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func previewButton(_ voice: String) -> some View {
        Button { preview(voice) } label: {
            Image(systemName: previewing == voice ? "ellipsis" : "play.fill").frame(width: 14, height: 14)
        }
        .disabled(previewing != nil || serverOK != true)
        .help("Hear this voice")
        .accessibilityLabel("Hear this voice")
        .frame(width: 44, alignment: .trailing)
    }

    func loadSettings(sliders: Bool = true) { send(URLRequest(url: InfiniteVoices.settingsURL), sliders: sliders) }

    /// Saves only the setting that changed, so one slider can never reset the other.
    func saveSettings(_ change: [String: Any]) {
        var req = URLRequest(url: InfiniteVoices.settingsURL)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: change)
        send(req, sliders: false)
    }

    /// Either way the server answers with all its settings, which the menu then shows.
    /// sliders: also speed and volume (not while one may be being dragged).
    private func send(_ req: URLRequest, sliders: Bool) {
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let j = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) else { return }
            DispatchQueue.main.async {
                if sliders {
                    speed = j["speed"] as? Double ?? 1.0
                    volume = j["volume"] as? Double ?? 1.0
                }
                model = j["model"] as? String ?? model
                switching = j["switching"] as? String ?? ""
                modelError = j["error"] as? String ?? ""
            }
        }.resume()
    }

    /// Plays a sample call in a voice, straight from the server, with speed and volume.
    func preview(_ voice: String) {
        previewing = voice
        var req = URLRequest(url: InfiniteVoices.speakURL)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "text": "Delta twelve thirty four, Kennedy tower, runway three one left, cleared for takeoff.", "voice": voice])
        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                previewing = nil
                if let data { Preview.shared.play(data, speed: speed, volume: volume) }
            }
        }.resume()
    }

    /// Checks the voice server and, once it answers, loads the speed and volume it has saved.
    func refresh() {
        URLSession.shared.dataTask(with: InfiniteVoices.healthURL) { data, _, _ in
            let ok = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["ok"] as? Bool ?? false
            DispatchQueue.main.async {
                serverOK = ok
                if ok { loadSettings() }
            }
        }.resume()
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
