import CryptoKit
import Foundation

struct RunResult: Sendable { var code: Int32; var out: String; var err: String }

private final class ProcBox: @unchecked Sendable {
    let p = Process()
    private let lock = NSLock()
    private var cancelled = false
    func start() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try p.run()
        }
    }
    func cancel() { lock.withLock { cancelled = true; if p.isRunning { p.terminate() } } }
}

/// 외부 명령 실행. Task가 취소되면 프로세스도 종료한다.
func runProcess(_ exe: String, _ args: [String]) async throws -> RunResult {
    let box = ProcBox()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<RunResult, Error>) in
            DispatchQueue.global().async {
                let o = Pipe(), e = Pipe()
                box.p.executableURL = URL(fileURLWithPath: exe)
                box.p.arguments = args
                box.p.standardInput = FileHandle.nullDevice
                box.p.standardOutput = o
                box.p.standardError = e
                do { try box.start() } catch { return c.resume(throwing: error) }
                nonisolated(unsafe) var err = Data()
                let g = DispatchGroup()
                g.enter()
                DispatchQueue.global().async { err = e.fileHandleForReading.readDataToEndOfFile(); g.leave() }
                let out = o.fileHandleForReading.readDataToEndOfFile()
                g.wait()
                box.p.waitUntilExit()
                c.resume(returning: RunResult(code: box.p.terminationStatus, out: String(decoding: out, as: UTF8.self), err: String(decoding: err, as: UTF8.self)))
            }
        }
    } onCancel: { box.cancel() }
}

func localStat(_ path: String) -> (size: Int64, mtime: Double)? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    return (Int64(st.st_size), Double(st.st_mtimespec.tv_sec))
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

func sha256(_ path: String) throws -> String {
    let f = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? f.close() }
    var h = SHA256()
    while try autoreleasepool(invoking: {
        guard let d = try f.read(upToCount: 4 << 20), !d.isEmpty else { return false }
        h.update(data: d)
        return true
    }) {}
    return h.finalize().map { String(format: "%02x", $0) }.joined()
}

func withTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { g in
        g.addTask { try await body() }
        g.addTask { try await Task.sleep(for: .seconds(seconds)); throw SFTPError.connectionLost }
        defer { g.cancelAll() }
        return try await g.next()!
    }
}

/// 동시 전송 수 제한.
actor Gate {
    private var free: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(_ n: Int) { free = n }
    func enter() async { if free > 0 { free -= 1 } else { await withCheckedContinuation { waiters.append($0) } } }
    func leave() { if waiters.isEmpty { free += 1 } else { waiters.removeFirst().resume() } }
}
