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
    private static let builtFor = "textModelBuiltFor"         // the same, once it is built

    /// Starts loading the accurate reader, unless that is under way or failed a moment ago.
    func load() {
        let go = lock.withLock { () -> Bool in
            guard !loading, !modelReady, Date() >= retryAt else { return false }
            loading = true
            return true
        }
        guard go else { return }
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        UserDefaults.standard.removeObject(forKey: Self.builtFor)
        UserDefaults.standard.set(Date(), forKey: Self.requestedAt)
        UserDefaults.standard.set(me, forKey: Self.requestedBy)
        UserDefaults.standard.synchronize()
        NSLog("InfiniteVoice banner: loading the accurate text reader, using the basic one meanwhile")
        let started = Date()
        let how = NSWorkspace.OpenConfiguration()
        how.createsNewApplicationInstance = true
        how.activates = false
        how.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: how) { [self] app, error in
            guard let app else {
                NSLog("InfiniteVoice banner: could not load the accurate text reader: %@", String(describing: error))
                return loaded(false, since: started)
            }
            DispatchQueue.global(qos: .utility).async { [self] in
                while !app.isTerminated, !(kill(app.processIdentifier, 0) != 0 && errno == ESRCH) { Thread.sleep(forTimeInterval: 0.5) }
                UserDefaults.standard.synchronize()
                loaded(UserDefaults.standard.integer(forKey: Self.builtFor) == me, since: started)
            }
        }
    }

    private func loaded(_ ok: Bool, since: Date) {
        NSLog("InfiniteVoice banner: accurate text reader %@ after %.0f s", ok ? "loaded" : "not loaded, trying again later", Date().timeIntervalSince(since))
        UserDefaults.standard.removeObject(forKey: Self.requestedBy)
        lock.withLock {
            loading = false
            modelReady = ok
            if !ok { failures += 1; retryAt = Date().addingTimeInterval(min(600, 30 * pow(2, Double(failures)))) }
        }
    }

    /// Called first thing when the app starts. If a running copy of the app asked for the model,
    /// this copy only builds it and quits. It must never go on to open as a second InfiniteVoice,
    /// so whether the other copy runs is asked of the system itself: the list of running apps
    /// (NSRunningApplication) can miss a copy that opened a moment ago.
    static func buildModelIfAsked() {
        let asker = UserDefaults.standard.integer(forKey: requestedBy)
        guard asker > 0, asker != Int(ProcessInfo.processInfo.processIdentifier),
              let at = UserDefaults.standard.object(forKey: requestedAt) as? Date, abs(at.timeIntervalSinceNow) < 600,
              kill(pid_t(asker), 0) == 0 || errno == EPERM else { return }
        let req = request(.accurate)
        guard let img = sample(), (try? VNImageRequestHandler(cgImage: img).perform([req])) != nil,
              req.results?.isEmpty == false else { exit(1) }
        UserDefaults.standard.set(asker, forKey: builtFor)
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
