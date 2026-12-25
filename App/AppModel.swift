import AppKit
import FileProvider
import Network
import ServiceManagement
import SwiftUI

final class EngineRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: ServerEngine] = [:]
    subscript(_ id: String) -> ServerEngine? {
        get { lock.withLock { map[id] } }
        set { lock.withLock { map[id] = newValue } }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    @Published private(set) var servers: [ServerConfig] = []
    @Published private(set) var states: [String: ConnState] = [:]
    @Published private(set) var enabled: [String: Bool] = [:]
    @Published var message: String?
    let transfers = TransferCenter()

    private let engines = EngineRegistry()
    private var ipc: IPCServer?
    private let net = NWPathMonitor()
    private var window: NSWindow?
    private var file: URL { URL(fileURLWithPath: Paths.support + "/servers.json") }

    func start() {
        if IPCServer.anotherInstanceIsRunning() { NSApp.terminate(nil); return }
        let fm = FileManager.default
        for d in [Paths.support, Paths.staging, Paths.runtime] {
            try? fm.createDirectory(atPath: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        cleanStaging()
        if fm.fileExists(atPath: file.path) {
            do { servers = try JSONDecoder().decode([ServerConfig].self, from: Data(contentsOf: file)) } catch {
                // 읽지 못한 상태로 계속하면 Finder 위치까지 지워지므로 멈춘다.
                message = "서버 목록 파일을 읽을 수 없습니다: \(file.path)"
                showWindow(); return
            }
        }
        let engines = engines
        let server = IPCServer { r, p in
            guard let e = engines[r.domain] else { throw DriveError.unreachable("등록되지 않은 서버입니다") }
            return try await e.handle(r, progress: p)
        }
        do { try server.start(); ipc = server } catch { message = (error as? DriveError)?.text }
        for s in servers { launch(s) }
        Task { await syncDomains() }
        net.pathUpdateHandler = { [weak self] p in if p.status == .satisfied { Task { @MainActor in self?.pokeAll() } } }
        net.start(queue: .global())
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pokeAll() }
        }
        if servers.isEmpty { showWindow() }
    }

    func stop() async {
        for s in servers { await engines[s.id]?.stop() }
        unlink(Paths.endpoint)
    }

    /// 완료되지 않은 부분 파일은 이어받기에 쓰므로 2주 동안 보관한다.
    private func cleanStaging() {
        let fm = FileManager.default
        for n in (try? fm.contentsOfDirectory(atPath: Paths.staging)) ?? [] {
            let p = Paths.staging + "/" + n
            let d = (try? fm.attributesOfItem(atPath: p))?[.creationDate] as? Date ?? .distantPast
            if n.hasPrefix("up-") || d < Date().addingTimeInterval(-14 * 86400) { try? fm.removeItem(atPath: p) }
        }
    }

    private func pokeAll() { for s in servers { if let e = engines[s.id] { Task { await e.connection.poke() } } } }

    private func save() {
        do {
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
            try e.encode(servers).write(to: file, options: .atomic)
        } catch { message = "서버 목록을 저장할 수 없습니다: \(error.localizedDescription)" }
    }

    // MARK: 서버

    private nonisolated static func manager(_ s: ServerConfig) -> NSFileProviderManager? { NSFileProviderManager(for: domain(s)) }
    private nonisolated static func domain(_ s: ServerConfig) -> NSFileProviderDomain {
        NSFileProviderDomain(identifier: .init(s.id), displayName: s.name)
    }

    private func launch(_ s: ServerConfig) {
        do {
            let e = try ServerEngine(s, transfers: transfers, onState: { [weak self] st in
                Task { @MainActor in self?.stateChanged(s, st) }
            }, onChange: { Self.manager(s)?.signalEnumerator(for: .workingSet) { _ in } })
            engines[s.id] = e
            states[s.id] = .connecting
            Task { await e.start() }
        } catch { message = (error as? DriveError)?.text ?? error.localizedDescription }
    }

    private func stateChanged(_ s: ServerConfig, _ st: ConnState) {
        guard servers.contains(where: { $0.id == s.id }) else { return }
        states[s.id] = st
        guard st == .connected, let m = Self.manager(s) else { return }
        // 끊긴 동안 미뤄진 작업을 macOS가 다시 시도하게 한다.
        for c in [NSFileProviderError.serverUnreachable, .notAuthenticated] { m.signalErrorResolved(NSFileProviderError(c)) { _ in } }
        m.signalEnumerator(for: .workingSet) { _ in }
        Task { await refreshEnabled() }
    }

    private func syncDomains() async {
        do {
            let have = try await NSFileProviderManager.domains()
            for d in have where !servers.contains(where: { $0.id == d.identifier.rawValue }) {
                do { try await Self.removeDomain(d).map(reportKept) } catch { log.error("위치 제거 실패: \(error.localizedDescription)"); message = "Finder에서 이전 위치를 제거하지 못했습니다: \(error.localizedDescription)" }
                deleteDatabase(d.identifier.rawValue)
            }
            for s in servers where !have.contains(where: { $0.identifier.rawValue == s.id }) { try await NSFileProviderManager.add(Self.domain(s)) }
        } catch { message = "Finder에 등록하지 못했습니다: \(error.localizedDescription)" }
        await refreshEnabled()
    }

    /// 서버에 아직 올라가지 않은 항목이 없다고 확인될 때만 사본까지 모두 지운다.
    /// 있거나 확인할 수 없으면 macOS가 사본을 따로 보관하고 그 위치를 돌려준다.
    private nonisolated static func removeDomain(_ d: NSFileProviderDomain) async throws -> URL? {
        let pending = await PendingCheck.hasPending(d)
        log.info("위치 제거, 미전송 항목: \(pending)")
        return try await NSFileProviderManager.remove(d, mode: pending ? .preserveDirtyUserData : .removeAll)
    }
    private func reportKept(_ u: URL) {
        message = "아직 올라가지 않은 파일이 있어 사본을 보관했습니다: \(u.path)"
        NSWorkspace.shared.activateFileViewerSelecting([u])
    }
    private func deleteDatabase(_ id: String) {
        for x in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: ServerEngine.dbPath(id) + x) }
    }

    func refreshEnabled() async {
        guard let d = try? await NSFileProviderManager.domains() else { return }
        enabled = Dictionary(uniqueKeysWithValues: d.map { ($0.identifier.rawValue, $0.userEnabled) })
    }

    func validate(_ s: ServerConfig) -> String? {
        let n = s.name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return "이름을 입력하세요" }
        if n.contains("/") || n.contains(":") { return "이름에는 / 와 : 를 쓸 수 없습니다" }
        if servers.contains(where: { $0.id != s.id && $0.name.lowercased() == n.lowercased() }) { return "같은 이름의 서버가 있습니다" }
        if s.host.isEmpty { return "호스트를 입력하세요" }
        if s.host.hasPrefix("-") || s.user.hasPrefix("-") || s.host.contains(where: { $0.isWhitespace || "@:/".contains($0) }) { return "호스트에는 주소나 별칭만 입력하세요. 사용자와 포트는 따로 입력합니다" }
        if let p = s.port, !(1...65535).contains(p) { return "포트 번호가 올바르지 않습니다" }
        return nil
    }

    func upsert(_ s: ServerConfig) async {
        if let i = servers.firstIndex(where: { $0.id == s.id }) {
            let old = servers[i]
            guard old != s else { return }
            // 다른 서버나 다른 폴더를 가리키게 되면 이전 파일 정보를 섞지 않도록 새 위치로 다시 등록한다.
            if old.host != s.host || old.user != s.user || old.port != s.port || old.rootPath != s.rootPath || old.name != s.name {
                guard await remove(old, keepPassword: true) else { return }
                var n = s
                n.id = UUID().uuidString
                for k in ["", ":passphrase"] { if let v = Keychain.get(old.id + k) { Keychain.set(n.id + k, v); Keychain.delete(old.id + k) } }
                await add(n)
            } else {
                servers[i] = s
                save()
                await engines[s.id]?.stop()
                launch(s)
            }
        } else { await add(s) }
    }

    private func add(_ s: ServerConfig) async {
        servers.append(s)
        save()
        launch(s)
        await syncDomains()
    }

    @discardableResult
    func remove(_ s: ServerConfig, keepPassword: Bool = false) async -> Bool {
        do {
            try await Self.removeDomain(Self.domain(s)).map(reportKept)
        } catch let e as NSError where e.domain == NSFileProviderErrorDomain && e.code == NSFileProviderError.providerNotFound.rawValue {
        } catch { message = "Finder에서 제거하지 못했습니다: \(error.localizedDescription)"; return false }
        await engines[s.id]?.stop()
        engines[s.id] = nil
        servers.removeAll { $0.id == s.id }
        states[s.id] = nil
        save()
        deleteDatabase(s.id)
        if !keepPassword { Keychain.delete(s.id); Keychain.delete(s.id + ":passphrase") }
        return true
    }

    func setConnected(_ s: ServerConfig, _ on: Bool) { if let e = engines[s.id] { Task { await e.connection.setWanted(on) } } }
    func refreshNow() { for s in servers { if let e = engines[s.id] { Task { await e.poll(all: true) } } } }

    func openInFinder(_ s: ServerConfig) {
        Task {
            do {
                guard let m = Self.manager(s) else { throw CocoaError(.fileNoSuchFile) }
                NSWorkspace.shared.open(try await m.getUserVisibleURL(for: .rootContainer))
            } catch { message = "Finder에서 열 수 없습니다: \(error.localizedDescription)" }
            await refreshEnabled()
        }
    }

    // MARK: 기타

    var loginItem: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { message = "로그인 항목을 바꾸지 못했습니다: \(error.localizedDescription)" }
        }
    }

    func showWindow() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: ServersView().environmentObject(self)))
            w.title = "SSHDrive"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 700, height: 460))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        Task { await refreshEnabled() }
    }

    /// ~/.ssh/config에 있는 별칭들 (와일드카드 제외).
    static func sshAliases() -> [String] {
        guard let t = try? String(contentsOfFile: Paths.home + "/.ssh/config", encoding: .utf8) else { return [] }
        return t.split(whereSeparator: \.isNewline).flatMap { l -> [String] in
            let w = l.split(whereSeparator: { $0.isWhitespace || $0 == "=" }).map(String.init)
            guard w.first?.lowercased() == "host" else { return [] }
            return w.dropFirst().filter { !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!") }
        }
    }
}
