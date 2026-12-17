import Darwin
import Foundation
import UtterCore

/// Serves the JSON-lines control socket (`Paths.controlSocket`, 0600): one
/// request line in, one response line out, per connection. Accepting and
/// reading happen on a background queue; each request is handled on the main
/// actor by `handler`.
final class ControlServer: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (ControlRequest) async -> ControlResponse

    let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "utter.control", attributes: .concurrent)
    private var listenFD: Int32 = -1

    init(path: URL = Paths.controlSocket, handler: @escaping Handler) {
        self.path = path.path
        self.handler = handler
    }

    enum StartError: Error, CustomStringConvertible {
        case alreadyRunning(String)
        case io(String)

        var description: String {
            switch self {
            case .alreadyRunning(let p): return "another Utter is already serving \(p)"
            case .io(let m): return m
            }
        }
    }

    /// Binds and listens. Throws `.alreadyRunning` when another instance
    /// answers on the socket, so a second launch can quit instead of fighting
    /// over the hotkey.
    func start() throws {
        let dir = (path as NSString).deletingLastPathComponent
        try Paths.ensureDirectory(URL(fileURLWithPath: dir, isDirectory: true))
        if FileManager.default.fileExists(atPath: path) {
            if Self.someoneListens(at: path) { throw StartError.alreadyRunning(path) }
            unlink(path)  // stale, from a crash
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard path.utf8.count <= maxLen else { throw StartError.io("socket path too long: \(path)") }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.io("socket: \(String(cString: strerror(errno)))") }
        // Create the socket file 0600 from the start, not chmod it after.
        let oldMask = umask(0o177)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(oldMask)
        guard rc == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            throw StartError.io("bind \(path): \(err)")
        }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            throw StartError.io("listen: \(err)")
        }
        listenFD = fd
        queue.async { [weak self] in self?.acceptLoop(fd) }
        Log.info("control socket at \(path)")
    }

    func stop() {
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        unlink(path)
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return  // closed by stop()
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            // Same user only: the socket is 0600, and this rejects anything else.
            var uid: uid_t = 0
            var gid: gid_t = 0
            if getpeereid(client, &uid, &gid) != 0 || uid != getuid() {
                close(client)
                continue
            }
            queue.async { [weak self] in self?.serve(client) }
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var line = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while !line.contains(0x0A), line.count < 1 << 20 {
            let n = recv(fd, &buf, buf.count, 0)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { break }
            line.append(contentsOf: buf[0..<n])
        }
        guard !line.isEmpty else { return }
        if let end = line.firstIndex(of: 0x0A) { line = line[..<end] }

        let response: ControlResponse
        do {
            let request = try ControlCodec.decode(ControlRequest.self, from: line)
            let handler = self.handler
            let box = ResponseBox()
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                box.value = await handler(request)
                done.signal()
            }
            done.wait()
            response = box.value ?? .failure("no response")
        } catch {
            response = .failure("bad request: \(error.localizedDescription)")
        }
        guard let out = try? ControlCodec.encodeLine(response) else { return }
        out.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return }
                sent += n
            }
        }
    }

    /// Anything but "nothing listening" counts: a busy instance that times
    /// out is still running.
    private static func someoneListens(at path: String) -> Bool {
        do {
            _ = try ControlClient(socketPath: URL(fileURLWithPath: path)).send(.status, timeout: 2)
            return true
        } catch ControlClient.ClientError.appNotRunning {
            return false
        } catch {
            return true
        }
    }
}

private final class ResponseBox: @unchecked Sendable {
    var value: ControlResponse?
}
