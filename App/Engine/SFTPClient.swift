import Foundation
import Darwin

struct FileAttrs: Sendable {
    var size: Int64 = 0
    var mode: UInt32 = 0
    var mtime: Double = 0
    var isDir: Bool { mode & 0o170000 == 0o040000 }
    var isLink: Bool { mode & 0o170000 == 0o120000 }
    var isFile: Bool { mode & 0o170000 == 0o100000 }
    var version: String { "\(size)-\(Int64(mtime))" }
}

enum SFTPError: Error, Sendable {
    case connectionLost
    case eof
    case noSuchFile
    case permission
    case failure(String)
}

/// "ssh -s host sftp" 위에서 동작하는 SFTP v3 클라이언트. 요청은 파이프라인으로 보낸다.
final class SFTPClient: @unchecked Sendable {
    private let process = Process()
    private let inFD: Int32, outFD: Int32
    private let inPipe = Pipe(), outPipe = Pipe()
    private let lock = NSLock()
    private var pending: [UInt32: CheckedContinuation<(UInt8, Data), Error>] = [:]
    private var callbacks: [UInt32: Reply] = [:]
    private var nextID: UInt32 = 1
    private var alive = true
    private var extensions = Set<String>()
    private let writer = DispatchQueue(label: "local.sshdrive.sftp.write")

    var isAlive: Bool { lock.withLock { alive } }

    init(launch: String, arguments: [String]) throws {
        inFD = inPipe.fileHandleForWriting.fileDescriptor
        outFD = outPipe.fileHandleForReading.fileDescriptor
        process.executableURL = URL(fileURLWithPath: launch)
        process.arguments = arguments
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        _ = fcntl(inFD, F_SETNOSIGPIPE, 1)
        try process.run()
        let t = Thread { [self] in readLoop() }
        t.name = "sftp-read"
        t.start()
    }

    func close() {
        process.terminate()
        die()
    }

    private func die() {
        let waiting: [CheckedContinuation<(UInt8, Data), Error>] = lock.withLock {
            alive = false
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        waiting.forEach { $0.resume(throwing: SFTPError.connectionLost) }
        let replies: [Reply] = lock.withLock { defer { callbacks.removeAll() }; return Array(callbacks.values) }
        replies.forEach { $0.fulfil(.failure(SFTPError.connectionLost)) }
    }

    private func readLoop() {
        while let h = Frame.readFully(outFD, 4) {
            let n = h.reduce(0) { $0 << 8 | Int($1) }
            guard n >= 1, n < 1 << 24, let body = Frame.readFully(outFD, n) else { break }
            let type = body[0]
            var id: UInt32 = 0
            var rest = Data(body.dropFirst())
            if type != 2 {
                guard rest.count >= 4 else { break }
                id = rest.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
                rest = Data(rest.dropFirst(4))
            }
            let c = lock.withLock { pending.removeValue(forKey: id) }
            c?.resume(returning: (type, rest))
            if c == nil { lock.withLock { callbacks.removeValue(forKey: id) }?.fulfil(.success((type, rest))) }
        }
        die()
    }

    private func request(_ type: UInt8, id fixed: UInt32? = nil, _ payload: Data) async throws -> (UInt8, Data) {
        try await withCheckedThrowingContinuation { c in
            let id: UInt32? = lock.withLock {
                guard alive else { return nil }
                let id = fixed ?? nextID
                if fixed == nil { nextID = nextID == .max ? 1 : nextID + 1 }
                pending[id] = c
                return id
            }
            guard let id else { return c.resume(throwing: SFTPError.connectionLost) }
            var w = Writer()
            w.u32(UInt32(payload.count + (fixed == nil ? 5 : 1)))
            w.d.append(type)
            if fixed == nil { w.u32(id) }
            w.d.append(payload)
            let packet = w.d
            writer.async { [self] in
                if !Frame.writeFully(inFD, packet) { die() }
            }
        }
    }

    func handshake() async throws {
        var w = Writer(); w.u32(3)
        let (t, d) = try await request(1, id: 0, w.d)
        guard t == 2 else { throw SFTPError.failure("SFTP 초기화 실패") }
        var r = Reader(d)
        _ = try r.u32()
        while r.left > 0 { extensions.insert(try r.string()); _ = try r.string() }
    }

    // MARK: 직렬화

    struct Writer {
        var d = Data()
        mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) } }
        mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) } }
        mutating func bytes(_ b: Data) { u32(UInt32(b.count)); d.append(b) }
        mutating func string(_ s: String) { bytes(Data(s.utf8)) }
    }
    struct Reader {
        let d: Data
        var i = 0
        init(_ d: Data) { self.d = Data(d) }
        var left: Int { d.count - i }
        mutating func u32() throws -> UInt32 {
            guard left >= 4 else { throw SFTPError.failure("잘못된 SFTP 응답") }
            defer { i += 4 }
            return d[i..<i+4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        mutating func bytes() throws -> Data {
            let n = Int(try u32())
            guard left >= n else { throw SFTPError.failure("잘못된 SFTP 응답") }
            defer { i += n }
            return Data(d[i..<i+n])
        }
        mutating func string() throws -> String { String(decoding: try bytes(), as: UTF8.self) }
        mutating func attrs() throws -> FileAttrs {
            var a = FileAttrs()
            let f = try u32()
            if f & 1 != 0 { let hi = UInt64(try u32()), lo = UInt64(try u32()); a.size = Int64(truncatingIfNeeded: hi << 32 | lo) }
            if f & 2 != 0 { _ = try u32(); _ = try u32() }
            if f & 4 != 0 { a.mode = try u32() }
            if f & 8 != 0 { _ = try u32(); a.mtime = Double(try u32()) }
            if f & 0x8000_0000 != 0 { for _ in 0..<(try u32()) { _ = try bytes(); _ = try bytes() } }
            return a
        }
    }

    private func status(_ d: Data) throws {
        var r = Reader(d)
        let code = try r.u32()
        let msg = (try? r.string()) ?? ""
        switch code {
        case 0: return
        case 1: throw SFTPError.eof
        case 2: throw SFTPError.noSuchFile
        case 3: throw SFTPError.permission
        case 6, 7: throw SFTPError.connectionLost
        default: throw SFTPError.failure(msg)
        }
    }
    private func expect(_ want: UInt8, _ reply: (UInt8, Data)) throws -> Reader {
        if reply.0 == 101 { try status(reply.1) }
        guard reply.0 == want else { throw SFTPError.failure("예상하지 못한 SFTP 응답 \(reply.0)") }
        return Reader(reply.1)
    }
    private func simple(_ type: UInt8, _ w: Writer) async throws {
        let r = try await request(type, w.d)
        guard r.0 == 101 else { throw SFTPError.failure("예상하지 못한 SFTP 응답 \(r.0)") }
        try status(r.1)
    }

    // MARK: 메타데이터

    func stat(_ p: String) async throws -> FileAttrs { try await attrs(17, p) }
    func lstat(_ p: String) async throws -> FileAttrs { try await attrs(7, p) }
    private func attrs(_ t: UInt8, _ p: String) async throws -> FileAttrs {
        var w = Writer(); w.string(p)
        var r = try expect(105, try await request(t, w.d))
        return try r.attrs()
    }
    func realpath(_ p: String) async throws -> String { try await name(16, p) }
    func readlink(_ p: String) async throws -> String { try await name(19, p) }
    private func name(_ t: UInt8, _ p: String) async throws -> String {
        var w = Writer(); w.string(p)
        var r = try expect(104, try await request(t, w.d))
        guard try r.u32() >= 1 else { throw SFTPError.noSuchFile }
        return try r.string()
    }

    /// 전체 목록. 도중에 끊기면 일부만 돌려주지 않고 반드시 오류를 던진다.
    func list(_ p: String) async throws -> [(name: String, attrs: FileAttrs)] {
        var w = Writer(); w.string(p)
        var h = try expect(102, try await request(11, w.d))
        let handle = try h.bytes()
        var out: [(name: String, attrs: FileAttrs)] = []
        do {
            while true {
                var rw = Writer(); rw.bytes(handle)
                var r = try expect(104, try await request(12, rw.d))
                for _ in 0..<(try r.u32()) {
                    let raw = try r.bytes()
                    _ = try r.bytes()
                    let a = try r.attrs()
                    guard let n = String(data: raw, encoding: .utf8), n != ".", n != ".." else { continue }
                    out.append((n, a))
                }
            }
        } catch SFTPError.eof {
            try? await closeHandle(handle)
            return out
        } catch {
            try? await closeHandle(handle)
            throw error
        }
    }

    // MARK: 변경

    func mkdir(_ p: String) async throws { var w = Writer(); w.string(p); w.u32(0); try await simple(14, w) }
    func rmdir(_ p: String) async throws { var w = Writer(); w.string(p); try await simple(15, w) }
    func remove(_ p: String) async throws { var w = Writer(); w.string(p); try await simple(13, w) }
    /// 대상이 이미 있으면 실패하는 이름 변경.
    func rename(_ a: String, _ b: String) async throws { var w = Writer(); w.string(a); w.string(b); try await simple(18, w) }
    /// 대상을 원자적으로 덮어쓰는 이름 변경.
    func replace(_ a: String, _ b: String) async throws {
        guard extensions.contains("posix-rename@openssh.com") else { return try await rename(a, b) }
        var w = Writer(); w.string("posix-rename@openssh.com"); w.string(a); w.string(b)
        try await simple(200, w)
    }
    /// OpenSSH는 표준과 달리 (대상, 링크) 순서를 쓴다.
    func symlink(target: String, at p: String) async throws { var w = Writer(); w.string(target); w.string(p); try await simple(20, w) }
    func chmod(_ p: String, _ mode: UInt32) async throws { var w = Writer(); w.string(p); w.u32(4); w.u32(mode & 0o7777); try await simple(9, w) }
    func setTime(_ p: String, _ t: Double) async throws {
        let s = UInt32(clamping: Int64(t))
        var w = Writer(); w.string(p); w.u32(8); w.u32(s); w.u32(s)
        try await simple(9, w)
    }

    // MARK: 내용

    private func open(_ p: String, flags: UInt32) async throws -> Data {
        var w = Writer(); w.string(p); w.u32(flags); w.u32(0)
        var r = try expect(102, try await request(3, w.d))
        return try r.bytes()
    }
    /// 작은 파일을 새로 만든다. 같은 이름이 이미 있으면 실패한다.
    func createExclusive(_ p: String, _ data: Data) async throws {
        let h = try await open(p, flags: 2 | 8 | 0x20)
        var w = Writer(); w.bytes(h); w.u64(0); w.bytes(data)
        do { try await simple(6, w) } catch { try? await closeHandle(h); try? await remove(p); throw error }
        try await closeHandle(h)
    }
    private func closeHandle(_ h: Data) async throws { var w = Writer(); w.bytes(h); try await simple(4, w) }

    private static let chunk = 32768, window = 128

    /// 이어서 받는다. 앞에서부터 순서대로 기록하므로 끊겨도 로컬 파일은 항상 올바른 앞부분이다.
    /// 시작한 위치를 돌려준다(0이면 처음부터 받은 것).
    func download(_ p: String, to local: String, size: Int64) async throws -> Int64 {
        let fd = Darwin.open(local, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw SFTPError.failure("로컬 파일을 만들 수 없습니다") }
        defer { Darwin.close(fd) }
        var start = Int64(lseek(fd, 0, SEEK_END))
        if start > size { ftruncate(fd, 0); start = 0 }
        let h = try await open(p, flags: 1)
        var queue: [(len: Int, task: Task<Data, Error>)] = []
        defer { queue.forEach { $0.task.cancel() } }
        do {
            var asked = start, off = start
            while off < size {
                try Task.checkCancellation()
                while queue.count < Self.window, asked < size {
                    let o = asked, len = Int(min(Int64(Self.chunk), size - o))
                    queue.append((len, Task { try await self.read(h, o, len) }))
                    asked += Int64(len)
                }
                let head = queue.removeFirst()
                let d = try await head.task.value
                guard d.count == head.len else { throw SFTPError.failure("받는 동안 원격 파일이 짧아졌습니다") }
                let n = d.withUnsafeBytes { pwrite(fd, $0.baseAddress, d.count, off) }
                guard n == d.count else { throw SFTPError.failure("디스크에 쓸 수 없습니다: \(String(cString: strerror(errno)))") }
                off += Int64(n)
            }
        } catch {
            try? await closeHandle(h)
            throw error
        }
        try? await closeHandle(h)
        return start
    }

    private func read(_ h: Data, _ off: Int64, _ len: Int) async throws -> Data {
        var out = Data()
        while out.count < len {
            var w = Writer(); w.bytes(h); w.u64(UInt64(off) + UInt64(out.count)); w.u32(UInt32(len - out.count))
            do {
                var r = try expect(103, try await request(5, w.d))
                out.append(try r.bytes())
            } catch SFTPError.eof { break }
        }
        return out
    }

    /// 원격에 이미 올라간 앞부분(resume 바이트) 다음부터 이어서 올린다. 시작한 위치를 돌려준다.
    func upload(_ local: String, to p: String, resume: Int64) async throws -> Int64 {
        let fd = Darwin.open(local, O_RDONLY)
        guard fd >= 0 else { throw SFTPError.failure("로컬 파일을 열 수 없습니다") }
        defer { Darwin.close(fd) }
        let size = Int64(lseek(fd, 0, SEEK_END))
        let start = resume <= size ? resume : 0
        let h = try await open(p, flags: start == 0 ? 2 | 8 | 0x10 : 2 | 8)
        var queue: [Task<Void, Error>] = []
        defer { queue.forEach { $0.cancel() } }
        do {
            var off = start
            while off < size || !queue.isEmpty {
                try Task.checkCancellation()
                while queue.count < Self.window, off < size {
                    var buf = Data(count: Int(min(Int64(Self.chunk), size - off)))
                    let at = off
                    let n = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, at) }
                    guard n == buf.count else { throw SFTPError.failure("로컬 파일을 읽을 수 없습니다") }
                    // 순서대로 줄을 세워야 끊겼을 때 원격 파일이 빈틈 없는 앞부분으로 남는다.
                    var w = Writer(); w.bytes(h); w.u64(UInt64(off)); w.bytes(buf)
                    queue.append(send(6, w))
                    off += Int64(n)
                }
                try await queue.removeFirst().value
            }
        } catch {
            try? await closeHandle(h)
            throw error
        }
        try await closeHandle(h)
        return start
    }

    /// 호출한 순서 그대로 전송 줄에 넣고, 응답은 Task로 돌려준다.
    private func send(_ type: UInt8, _ w: Writer) -> Task<Void, Error> {
        let box = Reply()
        let id: UInt32? = lock.withLock {
            guard alive else { return nil }
            let id = nextID
            nextID = nextID == .max ? 1 : nextID + 1
            callbacks[id] = box
            return id
        }
        if let id {
            var head = Writer(); head.u32(UInt32(w.d.count + 5)); head.d.append(type); head.u32(id)
            let packet = head.d + w.d
            writer.async { [self] in if !Frame.writeFully(inFD, packet) { die() } }
        } else { box.fulfil(.failure(SFTPError.connectionLost)) }
        return Task {
            let r = try await box.value()
            guard r.0 == 101 else { throw SFTPError.failure("예상하지 못한 SFTP 응답 \(r.0)") }
            try self.status(r.1)
        }
    }

    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<(UInt8, Data), Error>?
        private var waiter: CheckedContinuation<(UInt8, Data), Error>?
        func fulfil(_ r: Result<(UInt8, Data), Error>) {
            let w: CheckedContinuation<(UInt8, Data), Error>? = lock.withLock { result = r; defer { waiter = nil }; return waiter }
            w?.resume(with: r)
        }
        func value() async throws -> (UInt8, Data) {
            try await withCheckedThrowingContinuation { c in
                let r: Result<(UInt8, Data), Error>? = lock.withLock { if result == nil { waiter = c }; return result }
                if let r { c.resume(with: r) }
            }
        }
    }
}
