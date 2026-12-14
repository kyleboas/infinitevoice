// Speech synthesizer audio unit (ausp). Speech units render offline, so blocking
// the render call while audio streams in from the local Qwen server is fine.

import AVFoundation
import os

private let log = Logger(subsystem: "com.kyleboas.qwenvoice", category: "synth")
private let sampleRate = 24_000.0

/// Audio streamed from the server for the current request.
private final class Stream: @unchecked Sendable {
    let cond = NSCondition()
    var samples: [Float] = []
    var readIndex = 0
    var finished = false
    private var fd: Int32 = -1

    /// Talks HTTP/1.0 to the Qwen server over a Unix socket in the shared app-group
    /// folder. Speech extensions may not use the network, so no TCP here.
    func start(text: String, spec: InfiniteVoiceSpec) {
        let body = (try? JSONSerialization.data(withJSONObject: [
            "text": text, "voice": spec.speaker,
            "apply": true,  // server applies the menu bar speed and volume
        ])) ?? Data()
        Thread.detachNewThread { [self] in run(body: body) }
    }

    private func finish() {
        cond.lock(); finished = true; cond.broadcast(); cond.unlock()
    }

    private func run(body: Data) {
        guard let path = InfiniteVoices.socketPath else { log.error("no app group folder"); return finish() }
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return finish() }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            path.utf8CString.withUnsafeBytes { src in buf.copyMemory(from: UnsafeRawBufferPointer(rebasing: src.prefix(buf.count - 1))) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok else {
            log.error("Qwen server not reachable at \(path, privacy: .public): \(String(cString: strerror(errno)), privacy: .public)")
            close(sock); return finish()
        }
        cond.lock(); fd = sock; let cancelled = finished; cond.unlock()
        if cancelled { close(sock); return }

        var req = Data("POST /speak HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        req.append(body)
        _ = req.withUnsafeBytes { Darwin.write(sock, $0.baseAddress, $0.count) }

        var headerDone = false
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(sock, &buf, buf.count)
            if n <= 0 { break }
            pending.append(buf, count: n)
            if !headerDone {
                guard let r = pending.range(of: Data("\r\n\r\n".utf8)) else { continue }
                pending.removeSubrange(..<r.upperBound)
                headerDone = true
            }
            let whole = pending.count / 4 * 4
            if whole > 0 {
                cond.lock()
                pending.prefix(whole).withUnsafeBytes { samples.append(contentsOf: $0.bindMemory(to: Float.self)) }
                cond.broadcast()
                cond.unlock()
                pending.removeFirst(whole)
                pending = Data(pending)  // reset indices
            }
        }
        cond.lock(); fd = -1; cond.unlock()
        close(sock)
        finish()
    }

    func cancel() {
        cond.lock()
        finished = true
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        cond.broadcast()
        cond.unlock()
    }

    /// Copies up to `count` samples into `out`, waiting for the server if needed.
    /// Returns (written, done).
    func read(into out: UnsafeMutablePointer<Float>, count: Int) -> (Int, Bool) {
        cond.lock(); defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(20)
        while samples.count - readIndex < count && !finished {
            if !cond.wait(until: deadline) { finished = true; break }
        }
        let n = min(count, samples.count - readIndex)
        if n > 0 {
            samples.withUnsafeBufferPointer { buf in
                out.update(from: buf.baseAddress! + readIndex, count: n)
            }
            readIndex += n
        }
        return (n, finished && readIndex >= samples.count)
    }
}

public class InfiniteVoiceAudioUnit: AVSpeechSynthesisProviderAudioUnit, @unchecked Sendable {
    private var outputBus: AUAudioUnitBus
    private var _outputBusses: AUAudioUnitBusArray!
    private let format: AVAudioFormat
    private let streamLock = NSLock()
    private var stream: Stream?

    @objc override init(componentDescription: AudioComponentDescription,
                        options: AudioComponentInstantiationOptions) throws {
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                               channels: 1, interleaved: false)!
        outputBus = try AUAudioUnitBus(format: format)
        try super.init(componentDescription: componentDescription, options: options)
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
        let gain = AUParameterTree.createParameter(withIdentifier: "gain", name: "Gain", address: 0,
                                                   min: 0, max: 1, unit: .linearGain, unitName: nil,
                                                   flags: [.flag_IsReadable, .flag_IsWritable],
                                                   valueStrings: nil, dependentParameters: nil)
        gain.value = 1
        parameterTree = AUParameterTree.createTree(withChildren: [gain])
    }

    private static let voices = InfiniteVoices.providerVoices

    public override var outputBusses: AUAudioUnitBusArray { _outputBusses }

    public override var channelCapabilities: [NSNumber] { [0, 1] }

    public override var speechVoices: [AVSpeechSynthesisProviderVoice] {
        get { Self.voices }
        set {}
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        return { [weak self] actionFlags, _, frameCount, _, outputAudioBufferList, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(outputAudioBufferList)
            let buffer = abl[0]
            let frames = buffer.mData!.assumingMemoryBound(to: Float.self)
            let count = Int(frameCount)

            self?.streamLock.lock()
            let stream = self?.stream
            self?.streamLock.unlock()

            var written = 0
            var done = true
            if let stream {
                (written, done) = stream.read(into: frames, count: count)
            }
            if written < count {
                (frames + written).update(repeating: 0, count: count - written)
            }
            abl[0].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            if done {
                actionFlags.pointee = .offlineUnitRenderAction_Complete
            }
            return noErr
        }
    }

    public override func synthesizeSpeechRequest(_ speechRequest: AVSpeechSynthesisProviderRequest) {
        let text = Self.plainText(fromSSML: speechRequest.ssmlRepresentation)
        let spec = InfiniteVoices.spec(for: speechRequest.voice.identifier) ?? InfiniteVoices.all[0]
        log.info("speak [\(spec.speaker, privacy: .public)] \(text, privacy: .public)")
        let s = Stream()
        streamLock.lock()
        stream?.cancel()
        stream = s
        streamLock.unlock()
        s.start(text: text, spec: spec)
    }

    public override func cancelSpeechRequest() {
        streamLock.lock()
        stream?.cancel()
        stream = nil
        streamLock.unlock()
    }

    static func plainText(fromSSML ssml: String) -> String {
        var t = ssml.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (k, v) in ["&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'", "&amp;": "&"] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
