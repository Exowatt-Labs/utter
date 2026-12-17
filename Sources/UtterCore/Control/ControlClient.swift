import Darwin
import Foundation

/// Talks to the running app over its control socket. One request per connection.
public struct ControlClient: Sendable {
    public enum ClientError: Error, LocalizedError, Equatable {
        case appNotRunning(String)
        case timeout(String)
        case badResponse(String)
        case io(String)

        public var errorDescription: String? {
            switch self {
            case .appNotRunning(let path):
                return "Utter is not running (nothing listening on \(path)). Start it with `open -a Utter`."
            case .timeout(let msg), .badResponse(let msg), .io(let msg):
                return msg
            }
        }
    }

    public let socketPath: String

    public init(socketPath: URL = Paths.controlSocket) {
        self.socketPath = socketPath.path
    }

    /// Sends `request` and waits up to `timeout` seconds for the response line.
    /// `dictate_file` runs a transcription, so give it a longer timeout.
    public func send(_ request: ControlRequest, timeout: TimeInterval = 5) throws -> ControlResponse {
        let fd = try connect(timeout: timeout)
        defer { close(fd) }

        let deadline = Date().addingTimeInterval(timeout)
        let line = try ControlCodec.encodeLine(request)
        try line.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN { throw ClientError.timeout("timed out sending \(request.command) to Utter") }
                    throw ClientError.io("cannot send to \(socketPath): \(String(cString: strerror(errno)))")
                }
                sent += n
            }
        }

        var response = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while !response.contains(0x0A) {
            if Date() > deadline { throw ClientError.timeout("Utter did not answer \(request.command) within \(Int(timeout)) s") }
            let n = recv(fd, &buf, buf.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN { throw ClientError.timeout("Utter did not answer \(request.command) within \(Int(timeout)) s") }
                throw ClientError.io("cannot read from \(socketPath): \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            response.append(contentsOf: buf[0..<n])
        }
        guard let end = response.firstIndex(of: 0x0A) else {
            throw ClientError.badResponse("Utter closed the connection without answering \(request.command)")
        }
        do {
            return try ControlCodec.decode(ControlResponse.self, from: response[..<end])
        } catch {
            throw ClientError.badResponse("unreadable response to \(request.command): \(error.localizedDescription)")
        }
    }

    private func connect(timeout: TimeInterval) throws -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard socketPath.utf8.count <= maxLen else {
            throw ClientError.io("socket path is longer than \(maxLen) bytes: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: socketPath.utf8)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.io("cannot create socket: \(String(cString: strerror(errno)))") }

        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            let err = errno
            close(fd)
            if err == ENOENT || err == ECONNREFUSED { throw ClientError.appNotRunning(socketPath) }
            throw ClientError.io("cannot connect to \(socketPath): \(String(cString: strerror(err)))")
        }
        return fd
    }
}
