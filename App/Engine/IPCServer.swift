import Foundation
import Darwin

/// Finder 확장의 요청을 받는 창구. 127.0.0.1에서만 듣고, 토큰이 맞는 요청만 처리한다.
final class IPCServer: @unchecked Sendable {
    typealias Handler = @Sendable (IPCRequest, @escaping @Sendable (Double) -> Void) async throws -> IPCReply
    private let handler: Handler
    private let token = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
    private let readers = DispatchQueue(label: "local.sshdrive.ipc.read", attributes: .concurrent)

    init(_ h: @escaping Handler) { handler = h }

    static func anotherInstanceIsRunning() -> Bool {
        guard let c = Frame.connect() else { return false }
        close(c.fd)
        return true
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = Frame.loopback(0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in bind(fd, p, len) == 0 && listen(fd, 64) == 0 && getsockname(fd, p, &len) == 0 }
        }
        guard fd >= 0, ok else { throw DriveError.other("내부 통신 포트를 열 수 없습니다") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let e = try JSONEncoder().encode(Endpoint(port: UInt16(bigEndian: a.sin_port), token: token))
        unlink(Paths.endpoint)
        guard FileManager.default.createFile(atPath: Paths.endpoint, contents: e, attributes: [.posixPermissions: 0o600]) else { throw DriveError.other("내부 통신 파일을 쓸 수 없습니다") }
        let t = Thread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; usleep(100_000); continue }
                var one: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
                setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, 4)
                _ = fcntl(c, F_SETFD, FD_CLOEXEC)
                var tv = timeval(tv_sec: 5, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                readers.async { self.serve(c) }
            }
        }
        t.name = "ipc-accept"
        t.start()
    }

    private func serve(_ fd: Int32) {
        guard let r = Frame.receive(fd, IPCRequest.self), r.token == token else { close(fd); return }
        let out = DispatchQueue(label: "local.sshdrive.ipc.write")
        let task = Task { [handler] in
            var reply: IPCReply
            do {
                reply = try await handler(r) { p in out.async { _ = Frame.send(fd, IPCReply(done: false, progress: p)) } }
            } catch {
                let e = error as? DriveError ?? .other(error is CancellationError ? "취소됨" : error.localizedDescription)
                reply = IPCReply(error: e.code, message: e.text)
                if case .collision(let i) = e { reply.item = i }
            }
            return reply
        }
        // 요청 뒤에는 상대가 아무것도 보내지 않으므로, 읽을 것이 생기면 연결이 끊긴 것이다.
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: out)
        src.setEventHandler { task.cancel(); src.cancel() }
        src.setCancelHandler {}
        src.resume()
        Task {
            let reply = await task.value
            out.async {
                src.cancel()
                _ = Frame.send(fd, reply)
                out.async { close(fd) }
            }
        }
    }
}
