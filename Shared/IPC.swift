import Foundation
import Darwin

/// 앱(엔진)과 Finder 확장이 함께 쓰는 경로.
/// 확장은 샌드박스 안에 있으므로 NSHomeDirectory()가 아니라 실제 홈을 구한다.
enum Paths {
    static let home = String(cString: getpwuid(getuid())!.pointee.pw_dir)
    static let support = home + "/Library/Application Support/SSHDrive"
    /// 앱이 실행될 때마다 새로 쓰는 {port, token}. 본인만 읽을 수 있다(0600).
    static let endpoint = support + "/endpoint.json"
    static let staging = support + "/Staging"
    /// 공백 없는 짧은 경로가 필요하다 (ssh 제어 소켓 104자 제한).
    static let runtime = home + "/Library/Caches/local.sshdrive"
}

struct RemoteItem: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case file, dir, link }
    var id: String          // "root" 또는 "i<번호>"
    var parent: String
    var name: String
    var kind: Kind
    var size: Int64
    var mtime: Double
    var exec: Bool
    var link: String?
    var contentVersion: String
    var metadataVersion: String
}

/// 샌드박스가 유닉스 소켓을 막아서 루프백 TCP + 토큰을 쓴다.
struct Endpoint: Codable, Sendable { var port: UInt16; var token: String }

struct IPCRequest: Codable, Sendable {
    enum Op: String, Codable, Sendable { case item, list, anchor, changes, fetch, create, modify, delete }
    var op: Op
    var domain: String
    var token: String?
    var id: String?
    var parent: String?
    var name: String?
    var kind: RemoteItem.Kind?
    var path: String?       // 업로드할 로컬 사본
    var link: String?
    var mtime: Double?
    var exec: Bool?
    var base: String?       // 수정의 기준이 된 contentVersion
    var anchor: String?
    var recursive: Bool?
    var mayExist: Bool?
}

struct IPCReply: Codable, Sendable {
    var done = true
    var progress: Double?
    var error: String?
    var message: String?
    var item: RemoteItem?
    var items: [RemoteItem]?
    var deleted: [String]?
    var anchor: String?
    var more: Bool?
    var path: String?
}

enum DriveError: Error, Sendable {
    case noSuchItem
    case unreachable(String)
    case auth(String)
    case collision(RemoteItem?)
    case notEmpty
    case permission(String)
    case excluded
    case expired
    case other(String)

    var code: String {
        switch self {
        case .noSuchItem: "noSuchItem"
        case .unreachable: "unreachable"
        case .auth: "auth"
        case .collision: "collision"
        case .notEmpty: "notEmpty"
        case .permission: "permission"
        case .excluded: "excluded"
        case .expired: "expired"
        case .other: "other"
        }
    }
    var text: String {
        switch self {
        case .noSuchItem: "항목을 찾을 수 없습니다"
        case .unreachable(let m), .auth(let m), .permission(let m), .other(let m): m
        case .collision: "같은 이름의 항목이 이미 있습니다"
        case .notEmpty: "폴더가 비어 있지 않습니다"
        case .excluded: "동기화하지 않는 파일입니다"
        case .expired: "변경 기록이 만료되었습니다"
        }
    }
    init(code: String, message: String, item: RemoteItem?) {
        switch code {
        case "noSuchItem": self = .noSuchItem
        case "unreachable": self = .unreachable(message)
        case "auth": self = .auth(message)
        case "collision": self = .collision(item)
        case "notEmpty": self = .notEmpty
        case "permission": self = .permission(message)
        case "excluded": self = .excluded
        case "expired": self = .expired
        default: self = .other(message)
        }
    }
}

/// 길이(4바이트 빅엔디언) + JSON 프레임.
enum Frame {
    static func readFully(_ fd: Int32, _ n: Int) -> Data? {
        var d = Data(count: n), got = 0
        while got < n {
            let r = d.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
            if r > 0 { got += r } else if r < 0 && errno == EINTR { continue } else { return nil }
        }
        return d
    }
    static func writeFully(_ fd: Int32, _ d: Data) -> Bool {
        var off = 0
        while off < d.count {
            let r = d.withUnsafeBytes { write(fd, $0.baseAddress! + off, d.count - off) }
            if r > 0 { off += r } else if r < 0 && errno == EINTR { continue } else { return false }
        }
        return true
    }
    static func send<T: Encodable>(_ fd: Int32, _ v: T) -> Bool {
        guard let body = try? JSONEncoder().encode(v) else { return false }
        var n = UInt32(body.count).bigEndian
        return writeFully(fd, Data(bytes: &n, count: 4) + body)
    }
    static func receive<T: Decodable>(_ fd: Int32, _ t: T.Type) -> T? {
        guard let h = readFully(fd, 4) else { return nil }
        let n = h.reduce(0) { $0 << 8 | Int($1) }
        guard n > 0, n < 1 << 28, let body = readFully(fd, n) else { return nil }
        return try? JSONDecoder().decode(t, from: body)
    }
    static func connect() -> (fd: Int32, token: String)? {
        guard let d = FileManager.default.contents(atPath: Paths.endpoint),
              let e = try? JSONDecoder().decode(Endpoint.self, from: d) else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
        var a = loopback(e.port)
        let r = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r != 0 { close(fd); return nil }
        return (fd, e.token)
    }
    static func loopback(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }
}

/// 확장 쪽 호출기. 연결 하나가 요청 하나이고, 연결을 끊으면 취소된다.
final class IPCCall: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false
    private static let queue = DispatchQueue(label: "local.sshdrive.ipc", attributes: .concurrent)

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }

    func run(_ r: IPCRequest, progress: ((Double) -> Void)? = nil, completion: @escaping (Result<IPCReply, Error>) -> Void) {
        Self.queue.async {
            guard let (s, token) = Frame.connect() else {
                return completion(.failure(DriveError.unreachable("SSHDrive 앱이 실행 중이 아닙니다")))
            }
            self.lock.lock()
            self.fd = s
            let stop = self.cancelled
            self.lock.unlock()
            defer {
                self.lock.lock(); self.fd = -1; self.lock.unlock()
                close(s)
            }
            if stop { return completion(.failure(CocoaError(.userCancelled))) }
            var r = r
            r.token = token
            guard Frame.send(s, r) else { return completion(.failure(DriveError.unreachable("SSHDrive 앱과의 연결이 끊어졌습니다"))) }
            while true {
                guard let reply = Frame.receive(s, IPCReply.self) else {
                    self.lock.lock(); let c = self.cancelled; self.lock.unlock()
                    return completion(.failure(c ? CocoaError(.userCancelled) : DriveError.unreachable("SSHDrive 앱과의 연결이 끊어졌습니다")))
                }
                if !reply.done { if let p = reply.progress { progress?(p) }; continue }
                if let e = reply.error {
                    return completion(.failure(DriveError(code: e, message: reply.message ?? "", item: reply.item)))
                }
                return completion(.success(reply))
            }
        }
    }
}
