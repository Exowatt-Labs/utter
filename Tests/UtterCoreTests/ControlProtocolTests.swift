import Darwin
import Foundation
import Testing
@testable import UtterCore

@Suite struct ControlProtocolTests {
    private func json<T: Encodable>(_ v: T) throws -> String {
        String(decoding: try ControlCodec.encodeLine(v), as: UTF8.self)
    }

    @Test func requestWireFormat() throws {
        #expect(try json(ControlRequest.status) == "{\"cmd\":\"status\"}\n")
        #expect(try json(ControlRequest.insertTest(text: "a \"quoted\"\nline")) == "{\"cmd\":\"insert_test\",\"text\":\"a \\\"quoted\\\"\\nline\"}\n")
        #expect(try json(ControlRequest.dictateFile(path: "/x/clip.wav")) == "{\"cmd\":\"dictate_file\",\"path\":\"/x/clip.wav\"}\n")
    }

    @Test func requestRoundTrip() throws {
        let all: [ControlRequest] = [.status, .start, .stop, .toggle, .cancel, .reload,
                                     .insertTest(text: "hello"), .dictateFile(path: "/a b/c.wav")]
        #expect(all.map(\.command) == ControlRequest.commands)
        for r in all {
            #expect(try ControlCodec.decode(ControlRequest.self, from: ControlCodec.encodeLine(r)) == r)
        }
        let e = #expect(throws: DecodingError.self) { try ControlCodec.decode(ControlRequest.self, from: Data(#"{"cmd":"explode"}"#.utf8)) }
        #expect("\(String(describing: e))".contains("unknown command explode"))
        #expect(throws: (any Error).self) { try ControlCodec.decode(ControlRequest.self, from: Data(#"{"cmd":"insert_test"}"#.utf8)) }
    }

    @Test func responseRoundTripAndOmitsAbsentFields() throws {
        #expect(try json(ControlResponse.failure("busy")) == "{\"error\":\"busy\",\"ok\":false}\n")
        #expect(try json(ControlResponse.success()) == "{\"ok\":true}\n")

        let status = AppStatus(state: .recording, engine: "whisper", model: "large-v3-turbo", engineReady: true,
                               hotkey: "right_option", mode: .hybrid, database: "ready", spooled: 2,
                               permissions: PermissionStatus(microphone: "granted", accessibility: "denied", inputMonitoring: "not_determined"))
        let t = Transcript(rawText: "hi", finalText: "Hi", engine: "whisper", model: "large-v3-turbo", audioMs: 900, latencyMs: 120)
        let r = ControlResponse.success(status: status, transcript: t)
        let line = try ControlCodec.encodeLine(r)
        #expect(line.filter { $0 == 0x0A }.count == 1, "exactly one newline, at the end")
        #expect(try ControlCodec.decode(ControlResponse.self, from: line) == r)
        #expect(try json(r).contains("\"state\":\"recording\""))
    }

    @Test func clientTalksToServer() throws {
        let sock = FileManager.default.temporaryDirectory.appendingPathComponent("utter-\(UUID().uuidString.prefix(8)).sock")
        defer { unlink(sock.path) }
        let server = try LineServer(path: sock.path) { req in
            switch req {
            case .insertTest(let text): return .success(message: "inserted \(text)")
            default: return .failure("unsupported \(req.command)")
            }
        }
        defer { server.stop() }

        let client = ControlClient(socketPath: sock)
        #expect(try client.send(.insertTest(text: "hello")) == .success(message: "inserted hello"))
        #expect(try client.send(.status) == .failure("unsupported status"))
    }

    @Test func clientReportsAppNotRunning() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("utter-missing-\(UUID().uuidString.prefix(8)).sock")
        let e = #expect(throws: ControlClient.ClientError.self) { try ControlClient(socketPath: missing).send(.status) }
        #expect(e == .appNotRunning(missing.path))
        #expect(e?.localizedDescription.contains("Utter is not running") == true)
    }

    @Test func clientTimesOut() throws {
        let sock = FileManager.default.temporaryDirectory.appendingPathComponent("utter-\(UUID().uuidString.prefix(8)).sock")
        defer { unlink(sock.path) }
        let server = try LineServer(path: sock.path, delay: 2) { _ in .success() }
        defer { server.stop() }
        let e = #expect(throws: ControlClient.ClientError.self) { try ControlClient(socketPath: sock).send(.status, timeout: 0.3) }
        guard case .timeout = e else { Issue.record("expected a timeout, got \(String(describing: e))"); return }
    }
}

/// A minimal one-request-per-connection JSON-lines server, standing in for the app.
private final class LineServer: @unchecked Sendable {
    private let fd: Int32
    private let thread: Thread

    init(path: String, delay: TimeInterval = 0, handle: @escaping @Sendable (ControlRequest) -> ControlResponse) throws {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        self.fd = fd
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0, listen(fd, 4) == 0 else { throw UtterError.io("bind \(path): \(String(cString: strerror(errno)))") }
        thread = Thread {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { return }
                // clientTimesOut's client is gone by the time the delayed reply goes out; without this
                // the send raises SIGPIPE and kills the whole test process.
                var on: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                var buf = [UInt8](repeating: 0, count: 4096)
                var data = Data()
                while !data.contains(0x0A) {
                    let n = recv(c, &buf, buf.count, 0)
                    if n <= 0 { break }
                    data.append(contentsOf: buf[0..<n])
                }
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                let response = (try? ControlCodec.decode(ControlRequest.self, from: data)).map(handle) ?? .failure("bad request")
                if let out = try? ControlCodec.encodeLine(response) {
                    _ = out.withUnsafeBytes { send(c, $0.baseAddress, $0.count, 0) }
                }
                close(c)
            }
        }
        thread.start()
    }

    func stop() {
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }
}
