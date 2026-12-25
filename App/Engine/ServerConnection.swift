import Foundation
import os

let log = Logger(subsystem: "local.sshdrive", category: "engine")

struct ServerConfig: Codable, Identifiable, Hashable, Sendable {
    var id = UUID().uuidString
    var name = ""
    var host = ""               // 호스트 이름 또는 ~/.ssh/config의 Host 별칭
    var user = ""
    var port: Int?
    var identityFile = ""
    var rootPath = ""           // 비어 있으면 홈 폴더
    var useTrash = true
    var sshOptions: [String] = [] // 추가 -o 옵션

    var loginArgs: [String] {
        var a: [String] = []
        if let port { a += ["-p", String(port)] }
        if !user.isEmpty { a += ["-l", user] }
        if !identityFile.isEmpty { a += ["-i", (identityFile as NSString).expandingTildeInPath] }
        for o in sshOptions { a += ["-o", o] }
        return a
    }
}

enum ConnState: Equatable, Sendable {
    case connecting, connected, retrying(String), needsAuth(String), stopped
}

/// 서버 하나당 ssh 마스터 연결 하나. 로그인은 한 번만 하고 모든 SFTP 채널이 이 연결을 함께 쓴다.
actor ServerConnection {
    let config: ServerConfig
    private let onState: @Sendable (ConnState) -> Void
    private(set) var state: ConnState = .connecting { didSet { if state != oldValue { onState(state) } } }
    private var master: Process?
    private var client: SFTPClient?
    private var connectTask: Task<SFTPClient, Error>?
    private var loop: Task<Void, Never>?
    private var wanted = true
    private var lastFailure = Date.distantPast
    private var poked = false

    private let sock: String
    nonisolated let script: String
    private let attemptFile: String
    private let errFile: String

    init(_ c: ServerConfig, onState: @escaping @Sendable (ConnState) -> Void) {
        config = c
        self.onState = onState
        let short = c.id.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        sock = Paths.runtime + "/cm-" + short
        script = Paths.runtime + "/ssh-" + short
        attemptFile = Paths.runtime + "/ask-" + short
        errFile = Paths.runtime + "/err-" + short
    }

    func start() {
        guard loop == nil else { return }
        // 이전 실행이 비정상 종료되어 남은 마스터 연결 정리
        if FileManager.default.fileExists(atPath: sock) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-S", sock, "-O", "exit", config.host]
            p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
            unlink(sock)
        }
        loop = Task { await maintain() }
    }

    func shutdown() {
        wanted = false
        loop?.cancel(); loop = nil
        drop()
        try? FileManager.default.removeItem(atPath: script)
    }

    func setWanted(_ on: Bool) {
        wanted = on
        if on { state = .connecting; lastFailure = .distantPast; poked = true } else { drop(); state = .stopped }
    }

    private func drop() {
        client?.close(); client = nil
        master?.terminate(); master = nil
    }

    /// 네트워크 변경이나 잠자기 해제 시 호출. 죽은 연결을 오래 기다리지 않고 바로 확인한다.
    func poke() async {
        if let c = client, c.isAlive {
            do { _ = try await withTimeout(6) { try await c.realpath(".") } } catch { log.info("연결 확인 실패, 다시 연결"); drop() }
        }
        lastFailure = .distantPast
        poked = true
    }

    private func maintain() async {
        var delay = 2.0
        while !Task.isCancelled {
            if wanted {
                if case .needsAuth = state {} else {
                    do { _ = try await sftp(); delay = 2 } catch { delay = min(delay * 2, 60) }
                }
            }
            var waited = 0.0
            let limit = client?.isAlive == true ? 3.0 : delay
            while waited < limit, !poked, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)); waited += 0.5 }
            if poked { poked = false; delay = 2 }
        }
    }

    /// 살아 있는 SFTP 채널. 끊어졌으면 다시 연결한다.
    func sftp() async throws -> SFTPClient {
        if let c = client, c.isAlive { return c }
        guard wanted else { throw DriveError.unreachable("연결이 해제된 서버입니다") }
        if case .needsAuth(let m) = state { throw DriveError.auth(m) }
        if let t = connectTask { return try await t.value }
        if Date().timeIntervalSince(lastFailure) < 1.5 { throw DriveError.unreachable("서버에 연결할 수 없습니다") }
        let t = Task { try await establish() }
        connectTask = t
        defer { connectTask = nil }
        do { return try await t.value } catch {
            lastFailure = Date()
            guard wanted else { throw error }
            if case DriveError.auth(let m) = error { state = .needsAuth(m) } else {
                state = .retrying((error as? DriveError)?.text ?? "연결이 끊어졌습니다")
            }
            throw error is DriveError ? error : DriveError.unreachable("서버에 연결할 수 없습니다")
        }
    }

    /// 전송 전용 SFTP 채널. 쓰고 나면 부른 쪽에서 닫는다.
    func extraChannel() async throws -> SFTPClient {
        _ = try await sftp()
        let c = try SFTPClient(launch: script, arguments: ["-s", config.host, "sftp"])
        do { try await withTimeout(20) { try await c.handshake() } } catch { c.close(); throw error }
        return c
    }

    private func establish() async throws -> SFTPClient {
        state = .connecting
        client?.close(); client = nil
        if master?.isRunning != true { try await startMaster() }
        let c = try SFTPClient(launch: script, arguments: ["-s", config.host, "sftp"])
        do { try await withTimeout(20) { try await c.handshake() } } catch {
            c.close()
            master?.terminate(); master = nil
            throw DriveError.unreachable("SFTP를 시작할 수 없습니다. 서버의 SFTP 설정을 확인하세요")
        }
        guard wanted else { c.close(); throw DriveError.unreachable("연결이 해제된 서버입니다") }
        client = c
        state = .connected
        log.info("연결됨")
        return c
    }

    private func startMaster() async throws {
        try? FileManager.default.createDirectory(atPath: Paths.runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for f in [sock, attemptFile, errFile] { unlink(f) }
        // 보조 명령은 반드시 마스터 연결만 쓴다. 마스터가 없으면 ProxyCommand=false 때문에 즉시 실패한다.
        let sub = (["-S", sock, "-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=false", "-o", "ClearAllForwardings=yes",
                    "-o", "RemoteCommand=none", "-o", "RequestTTY=no", "-a", "-x"] + config.loginArgs).map(shellQuote).joined(separator: " ")
        try "#!/bin/sh\nexec /usr/bin/ssh \(sub) \"$@\"\n".write(toFile: script, atomically: true, encoding: .utf8)
        Darwin.chmod(script, 0o700)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-M", "-N", "-S", sock, "-a", "-x", "-o", "ControlPersist=no", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
                       "-o", "ConnectTimeout=15", "-o", "ClearAllForwardings=yes", "-o", "RemoteCommand=none", "-o", "RequestTTY=no", "-o", "ForkAfterAuthentication=no"]
            + config.loginArgs + [config.host]
        var env = ProcessInfo.processInfo.environment
        env["SSH_ASKPASS"] = Bundle.main.executablePath!
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["SSHDRIVE_ASKPASS"] = attemptFile
        env["SSHDRIVE_ID"] = config.id
        env["SSHDRIVE_NAME"] = config.name
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: errFile, contents: nil, attributes: [.posixPermissions: 0o600])
        p.standardError = FileHandle(forWritingAtPath: errFile)
        try p.run()
        master = p
        // 비밀번호 입력을 기다릴 수 있으므로 프로세스가 살아 있는 동안 계속 기다린다.
        while p.isRunning {
            if FileManager.default.fileExists(atPath: sock) {
                if let r = try? await runProcess("/usr/bin/ssh", ["-S", sock, "-O", "check", config.host]), r.code == 0 { return }
            }
            guard wanted else { p.terminate(); throw DriveError.unreachable("연결이 해제된 서버입니다") }
            try await Task.sleep(for: .milliseconds(150))
        }
        master = nil
        let err = (try? String(contentsOfFile: errFile, encoding: .utf8)) ?? ""
        let asked = (try? String(contentsOfFile: attemptFile, encoding: .utf8)) ?? ""
        if err.contains("IDENTIFICATION HAS CHANGED") { throw DriveError.auth("서버의 호스트 키가 이전과 다릅니다. 서버를 재설치한 것이 아니라면 접속하지 마세요") }
        if asked.contains("cancelled") { throw DriveError.auth("로그인이 취소되었습니다") }
        if err.contains("Permission denied") || err.contains("Too many authentication failures") { throw DriveError.auth("로그인에 실패했습니다. 사용자 이름과 비밀번호 또는 키를 확인하세요") }
        if err.contains("Host key verification failed") { throw DriveError.auth("서버의 호스트 키를 확인하지 못했습니다") }
        let last = err.split(whereSeparator: \.isNewline).last.map(String.init) ?? "서버에 연결할 수 없습니다"
        throw DriveError.unreachable(last)
    }
}
