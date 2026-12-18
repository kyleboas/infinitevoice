#if BUNDLED
import AppKit
import CoreGraphics
import ServiceManagement

/// The downloadable app runs everything itself (no install scripts or launch agents):
/// it opens at login, stays hidden, and while Infinite Flight is open it shows its menu bar
/// icon and runs the voice server bundled inside it. When the game quits, the server stops
/// (freeing the voice model's memory) and the icon goes away.
@MainActor
final class Companion: ObservableObject {
    static let shared = Companion()
    @Published var visible = false
    /// A newer release on GitHub, shown in the menu with an Update button.
    @Published var updateVersion: String?
    @Published var updating = false
    private var server: Process?
    private static let firstRunKey = "companionFirstRunDone"

    func start() {
        // Open at login, but only once it lives in an Applications folder (not run from the disk image).
        if Bundle.main.bundlePath.contains("/Applications/"), SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.update() }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.update() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.stopServer() }
        }
        if !UserDefaults.standard.bool(forKey: Self.firstRunKey) {
            UserDefaults.standard.set(true, forKey: Self.firstRunKey)
            // Ask for Screen Recording now, so it is already allowed when the game opens.
            if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
            visible = true   // shown once, so people see it is installed
            let alert = NSAlert()
            alert.messageText = "InfiniteVoice is installed"
            alert.informativeText = "It runs in the background and appears in the menu bar whenever Infinite Flight is open.\n\nAllow Screen Recording for InfiniteVoice when macOS asks (System Settings → Privacy & Security → Screen & System Audio Recording), and set the ATC volume in Infinite Flight to 0."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        update()
        checkForUpdate()
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
            MainActor.assumeIsolated { self.checkForUpdate() }
        }
    }

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// Asks GitHub for the latest release (the version number only; nothing about this Mac is sent).
    func checkForUpdate() {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/kyleboas/infinitevoice/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else { return }
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            Task { @MainActor in
                self.updateVersion = latest.compare(Self.version, options: .numeric) == .orderedDescending ? latest : nil
            }
        }.resume()
    }

    /// Runs `infinitevoice update` on its own: it downloads the new release, quits this app and
    /// opens the new one.
    func installUpdate() {
        guard let res = Bundle.main.resourceURL else { return }
        updating = true
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/InfiniteVoice")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", "nohup \"$0\" update >> \"$1\" 2>&1 &",
                       res.appendingPathComponent("bin/infinitevoice").path,
                       logs.appendingPathComponent("update.log").path]
        try? p.run()
    }

    static var gameRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { ($0.bundleIdentifier ?? "").hasPrefix("com.infiniteflight") }
    }

    private func update() {
        if Self.gameRunning {
            visible = true
            startServer()
        } else {
            visible = false
            stopServer()
        }
    }

    private func startServer() {
        guard server == nil, let res = Bundle.main.resourceURL else { return }
        // Another copy of the server already running (a source install): use that one.
        if let data = try? Data(contentsOf: InfiniteVoices.healthURL), !data.isEmpty { return }
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/InfiniteVoice")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let logURL = logs.appendingPathComponent("server.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let p = Process()
        p.executableURL = res.appendingPathComponent("python/bin/python3.12")
        p.arguments = [res.appendingPathComponent("server/server.py").path]
        p.currentDirectoryURL = res.appendingPathComponent("server")
        p.qualityOfService = .userInteractive   // speech is waited on live: don't run it as background work
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"   // the app is signed: never write into it
        env["PYTHONNOUSERSITE"] = "1"
        p.environment = env
        if let log = try? FileHandle(forWritingTo: logURL) { p.standardOutput = log; p.standardError = log }
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.server === p else { return }
                self.server = nil
                // Crashed while the game is still open: start it again.
                if Self.gameRunning { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.update() } }
            }
        }
        do { try p.run(); server = p } catch { NSLog("InfiniteVoice: server failed to start: %@", "\(error)") }
    }

    private func stopServer() {
        guard let p = server else { return }
        server = nil
        p.terminate()
    }
}
#endif
