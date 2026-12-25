import Foundation
import os

/// Relays the speech extension's Unix socket (in the shared app-group folder) to the
/// voice server on 127.0.0.1:8822. The extension isn't allowed network access, and the
/// server can't enter the app-group folder, so the app sits in between.
final class Bridge: @unchecked Sendable {
    static let shared = Bridge()
    private let log = Logger(subsystem: "com.kyleboas.qwenvoice", category: "bridge")
    private(set) var running = false

    func start() {
        guard !running, let path = InfiniteVoices.socketPath else {
            log.error("bridge: no app group folder")
            return
        }
        unlink(path)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = Self.unixAddr(path)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard bound, listen(listener, 16) == 0 else {
            log.error("bridge bind failed: \(String(cString: strerror(errno)), privacy: .public)")
            close(listener)
            return
        }
        running = true
        log.notice("bridge listening at \(path, privacy: .public) exists=\(FileManager.default.fileExists(atPath: path))")
        Thread.detachNewThread {
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { continue }
                Thread.detachNewThread { Self.relay(client) }
            }
        }
    }

    private static func relay(_ client: Int32) {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        var sin = sockaddr_in()
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = in_port_t(8822).bigEndian
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else { close(server); close(client); return }
        Thread.detachNewThread {
            pump(from: client, to: server)
            shutdown(server, SHUT_WR)
        }
        pump(from: server, to: client)
        // Server finished (or client hung up): close both so the other pump ends.
        shutdown(client, SHUT_RDWR)
        shutdown(server, SHUT_RDWR)
        close(client)
        close(server)
    }

    private static func pump(from: Int32, to: Int32) {
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(from, &buf, buf.count)
            if n <= 0 { return }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBytes { Darwin.write(to, $0.baseAddress! + off, n - off) }
                if w <= 0 { return }
                off += w
            }
        }
    }

    static func unixAddr(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            path.utf8CString.withUnsafeBytes { src in
                buf.copyMemory(from: UnsafeRawBufferPointer(rebasing: src.prefix(buf.count - 1)))
            }
        }
        return addr
    }
}
