import AppKit
import CoreText
import Vision

/// Apple's two text readers. The accurate one is needed to read calls properly, but macOS has to
/// build its model first: after a macOS update, or when a nearly full disk made macOS empty its
/// caches, that takes a minute or more, and no other text can be read in the same app meanwhile.
/// So a second copy of the app, without a window or menu, builds it and quits. The basic reader,
/// which is ready at once, reads the calls until then.
final class TextReader: @unchecked Sendable {
    private var accurate: VNRecognizeTextRequest?
    private var basic: VNRecognizeTextRequest?
    private let lock = NSLock()
    private var modelReady = false
    private var loading = false
    private var retryAt = Date.distantPast
    private var failures = 0

    /// What was read, and whether by the accurate reader. nil: nothing could be read.
    func read(_ buf: CVPixelBuffer) -> (lines: [VNRecognizedTextObservation], accurate: Bool)? {
        if lock.withLock({ modelReady }) {
            let start = Date()
            let first = accurate == nil
            let req = accurate ?? Self.request(.accurate)
            do {
                try VNImageRequestHandler(cvPixelBuffer: buf, options: [:]).perform([req])
                accurate = req
                if first { NSLog("InfiniteVoice banner: using the accurate text reader (ready in %.1f s)", Date().timeIntervalSince(start)) }
                lock.withLock { failures = 0 }
                return (req.results ?? [], true)
            } catch {
                NSLog("InfiniteVoice banner: accurate text reader stopped working, using the basic one: %@", String(describing: error))
                accurate = nil
                lock.withLock { modelReady = false; failures += 1; retryAt = Date().addingTimeInterval(min(600, 30 * pow(2, Double(failures)))) }
            }
        }
        load()
        let req = basic ?? Self.request(.fast)
        do {
            try VNImageRequestHandler(cvPixelBuffer: buf, options: [:]).perform([req])
            basic = req
            return (req.results ?? [], false)
        } catch {
            if basic != nil { NSLog("InfiniteVoice banner: basic text reader error: %@", String(describing: error)) }
            basic = nil
            return nil
        }
    }

    private static func request(_ level: VNRequestTextRecognitionLevel) -> VNRecognizeTextRequest {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = level
        req.usesLanguageCorrection = false
        // On the processor, so the graphics chip stays free for the voices and the game.
        if let stages = try? req.supportedComputeStageDevices {
            for (stage, devices) in stages {
                if let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) {
                    try? req.setComputeDevice(cpu, for: stage)
                }
            }
        }
        return req
    }

    // MARK: Building the accurate reader's model

    private static let requestedBy = "textModelRequestedBy"   // process id of the app that wants it
    private static let requestedAt = "textModelRequestedAt"   // and when it asked
    private static let builder = "textModelBuilder"           // process id of the copy building it
    private static let builtAt = "textModelBuiltAt"           // when a copy last finished building it

    /// Starts loading the accurate reader, unless that is under way or failed a moment ago.
    func load() {
        let go = lock.withLock { () -> Bool in
            guard !loading, !modelReady, Date() >= retryAt else { return false }
            loading = true
            return true
        }
        guard go else { return }
        let started = Date()
        // The app was closed and opened again while a copy was still building: wait for that one.
        let building = pid_t(UserDefaults.standard.integer(forKey: Self.builder))
        if building != ProcessInfo.processInfo.processIdentifier, Self.running(building), Self.askedRecently {
            NSLog("InfiniteVoice banner: the accurate text reader is already being loaded, using the basic one meanwhile")
            return wait(for: building, since: started)
        }
        UserDefaults.standard.set(Date(), forKey: Self.requestedAt)
        UserDefaults.standard.set(Int(ProcessInfo.processInfo.processIdentifier), forKey: Self.requestedBy)
        UserDefaults.standard.synchronize()
        NSLog("InfiniteVoice banner: loading the accurate text reader, using the basic one meanwhile")
        let how = NSWorkspace.OpenConfiguration()
        how.createsNewApplicationInstance = true
        how.activates = false
        how.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: how) { [self] app, error in
            guard let app else {
                NSLog("InfiniteVoice banner: could not load the accurate text reader: %@", String(describing: error))
                return loaded(false, since: started)
            }
            wait(for: app.processIdentifier, since: started)
        }
    }

    /// `copy` can be gone already (its process id is then -1): with the model built before, it
    /// takes a fraction of a second. So what counts is whether one was built since it was asked for.
    private func wait(for copy: pid_t, since: Date) {
        DispatchQueue.global(qos: .utility).async { [self] in
            while Self.running(copy) { Thread.sleep(forTimeInterval: 0.5) }
            UserDefaults.standard.synchronize()
            let asked = UserDefaults.standard.object(forKey: Self.requestedAt) as? Date ?? since
            let built = UserDefaults.standard.object(forKey: Self.builtAt) as? Date ?? .distantPast
            loaded(built >= asked, since: since)
        }
    }

    /// Asked of the system itself: the list of running apps (NSRunningApplication) can miss a
    /// copy that opened a moment ago. (A sandboxed app may ask, but gets EPERM for "yes".)
    private static func running(_ pid: pid_t) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

    /// Process ids are used again after a while, so an old note of one means nothing.
    private static var askedRecently: Bool {
        (UserDefaults.standard.object(forKey: requestedAt) as? Date).map { abs($0.timeIntervalSinceNow) < 600 } ?? false
    }

    private func loaded(_ ok: Bool, since: Date) {
        NSLog("InfiniteVoice banner: accurate text reader %@ after %.0f s", ok ? "loaded" : "not loaded, trying again later", Date().timeIntervalSince(since))
        UserDefaults.standard.removeObject(forKey: Self.requestedBy)
        UserDefaults.standard.removeObject(forKey: Self.builder)
        lock.withLock {
            loading = false
            modelReady = ok
            if !ok { failures += 1; retryAt = Date().addingTimeInterval(min(600, 30 * pow(2, Double(failures)))) }
        }
    }

    /// Called first thing when the app starts. If a running copy of the app asked for the model,
    /// this copy only builds it and quits; it must never go on to open as a second InfiniteVoice.
    static func buildModelIfAsked() {
        let asker = UserDefaults.standard.integer(forKey: requestedBy), me = Int(ProcessInfo.processInfo.processIdentifier)
        guard asker != me, running(pid_t(asker)), askedRecently else { return }
        UserDefaults.standard.set(me, forKey: builder)
        UserDefaults.standard.synchronize()
        let req = request(.accurate)
        guard let img = sample(), (try? VNImageRequestHandler(cgImage: img).perform([req])) != nil,
              req.results?.isEmpty == false else { exit(1) }
        UserDefaults.standard.set(Date(), forKey: builtAt)
        UserDefaults.standard.synchronize()
        exit(0)
    }

    /// A picture with some text: every part of the model is only loaded when there is text to read.
    private static func sample() -> CGImage? {
        guard let c = CGContext(data: nil, width: 900, height: 60, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.setFillColor(CGColor(gray: 0.1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 900, height: 60))
        let look: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 22, nil),
                                                   .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)]
        c.textPosition = CGPoint(x: 12, y: 20)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Speedbird 286, Heathrow Tower, cleared to land Runway 27R", attributes: look)), c)
        return c.makeImage()
    }
}
