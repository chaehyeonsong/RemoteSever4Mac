import Foundation

/// 서버 하나의 파일 작업 전부. Finder 확장의 요청이 여기로 온다.
actor ServerEngine {
    let config: ServerConfig
    nonisolated let connection: ServerConnection
    private let store: Store
    private let transfers: TransferCenter
    private let onChange: @Sendable () -> Void
    private let gate = Gate(4), smallGate = Gate(12)

    private var rootPath: String?
    private var homePath: String?
    private var systemTrash: SystemTrash?
    /// 폴더별 세대 번호. 목록을 읽는 사이에 우리가 그 폴더를 바꿨으면 그 목록은 버린다.
    private var generation: [Int64: Int] = [:]
    private var busy: [Int64: Int] = [:]
    private var lastPolled: [Int64: Date] = [:]
    private var poller: Task<Void, Never>?

    static let trashName = ".sshdrive-trash"
    private static let smallFile: Int64 = 2 << 20

    init(_ c: ServerConfig, transfers: TransferCenter, onState: @escaping @Sendable (ConnState) -> Void, onChange: @escaping @Sendable () -> Void) throws {
        config = c
        self.transfers = transfers
        self.onChange = onChange
        connection = ServerConnection(c, onState: onState)
        store = try Store(path: Self.dbPath(c.id))
    }
    static func dbPath(_ id: String) -> String { Paths.support + "/\(id).sqlite" }

    func start() async {
        await connection.start()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                await self?.poll(all: false)
            }
        }
    }
    func stop() async { poller?.cancel(); await connection.shutdown() }

    // MARK: 경로

    private func sftp() async throws -> SFTPClient {
        let s = try await connection.sftp()
        if rootPath == nil {
            let home = try await s.realpath(".")
            homePath = home
            var r = config.rootPath.trimmingCharacters(in: .whitespaces)
            if r.isEmpty || r == "~" { r = home } else if r.hasPrefix("~/") { r = home + r.dropFirst() } else if !r.hasPrefix("/") { r = home + "/" + r }
            rootPath = try await s.realpath(r)
        }
        return s
    }
    private func path(_ id: Int64) throws -> String {
        guard let root = rootPath, let c = try store.components(id) else { throw DriveError.noSuchItem }
        return c.isEmpty ? root : join(root, c.joined(separator: "/"))
    }
    private func join(_ a: String, _ b: String) -> String { a.hasSuffix("/") ? a + b : a + "/" + b }
    private func parseID(_ s: String?) throws -> Int64 {
        guard let s, let i = Store.id(s) else { throw DriveError.noSuchItem }
        return i
    }
    private func checkName(_ n: String) throws -> String {
        let n = n.precomposedStringWithCanonicalMapping // 한글이 자모로 풀려 올라가지 않도록 NFC로
        guard !n.isEmpty, n != ".", n != "..", !n.contains("/"), !n.contains("\0") else { throw DriveError.other("사용할 수 없는 이름입니다") }
        return n
    }
    private static func isPart(_ n: String) -> Bool { n.hasPrefix(".sshdrive-") && n.hasSuffix(".part") }
    static func excluded(_ n: String) -> Bool { n == ".DS_Store" || n.hasPrefix("._") || n == ".Trash" || n == ".localized" || isPart(n) }

    private func translate(_ e: Error, _ what: String = "") -> Error {
        switch e {
        case SFTPError.connectionLost: DriveError.unreachable("서버와의 연결이 끊어졌습니다")
        case SFTPError.noSuchFile: DriveError.noSuchItem
        case SFTPError.permission: DriveError.permission("서버에서 권한이 거부되었습니다" + (what.isEmpty ? "" : ": \(what)"))
        case SFTPError.failure(let m): DriveError.other(m)
        default: e
        }
    }
    private func mutate<T>(_ dirs: [Int64], _ body: () async throws -> T) async throws -> T {
        defer { for d in dirs { generation[d, default: 0] += 1 } }
        do { return try await body() } catch { throw translate(error) }
    }

    // MARK: 요청 처리

    func handle(_ r: IPCRequest, progress: @escaping @Sendable (Double) -> Void) async throws -> IPCReply {
        switch r.op {
        case .item:
            guard let row = try store.row(try parseID(r.id)) else { throw DriveError.noSuchItem }
            return IPCReply(item: row.item)
        case .anchor:
            return IPCReply(anchor: "\(store.uuid):\(try store.lastSeq())")
        case .changes:
            let p = (r.anchor ?? "").split(separator: ":")
            guard p.count == 2, p[0] == store.uuid, let seq = Int64(p[1]) else { throw DriveError.expired }
            let c = try store.changes(after: seq)
            return IPCReply(items: c.rows.filter { $0.id != Store.root }.map(\.item), deleted: c.deleted.map(Store.key), anchor: "\(store.uuid):\(c.last)", more: c.more)
        case .list:
            let id = try parseID(r.id)
            var tries = 0
            while true {
                if let rows = try await refresh(id) {
                    try store.markListed(id)
                    return IPCReply(items: rows.map(\.item))
                }
                tries += 1
                if tries > 40 { throw DriveError.other("폴더가 계속 바뀌고 있어 목록을 읽지 못했습니다") }
                try await Task.sleep(for: .milliseconds(250))
            }
        case .fetch: return try await fetch(try parseID(r.id), progress)
        case .create: return try await create(r, progress)
        case .modify: return try await modify(r, progress)
        case .delete:
            try await delete(try parseID(r.id), recursive: r.recursive ?? false)
            return IPCReply()
        }
    }

    // MARK: 목록

    /// 폴더를 다시 읽어 대응표를 갱신한다. 읽는 사이 우리가 폴더를 바꿨으면 nil.
    private func refresh(_ id: Int64) async throws -> [Row]? {
        do {
            let s = try await sftp()
            guard let me = try store.row(id), me.kind == .dir else { throw DriveError.noSuchItem }
            guard busy[id, default: 0] == 0 else { return nil }
            let gen = generation[id, default: 0]
            let dir = try path(id)
            var found: [Row] = []
            var links: [String] = []
            for e in try await s.list(dir) where !Self.excluded(e.name) {
                if e.attrs.isLink { links.append(e.name) } else if e.attrs.isDir || e.attrs.isFile { found.append(Self.row(id, e.name, e.attrs)) }
            }
            if !links.isEmpty { found += try await resolve(links, in: dir, id, s) }
            guard generation[id, default: 0] == gen, busy[id, default: 0] == 0 else { return nil }
            lastPolled[id] = Date()
            return try reconcile(id, found)
        } catch { throw translate(error) }
    }

    private static func row(_ parent: Int64, _ name: String, _ a: FileAttrs) -> Row {
        Row(id: 0, parent: parent, name: name, display: name, kind: a.isDir ? .dir : .file, size: a.isDir ? 0 : a.size, mtime: a.mtime, exec: a.isFile && a.mode & 0o100 != 0, link: nil)
    }

    /// 심볼릭 링크는 가리키는 파일이나 폴더로 보여 준다. 끊어진 링크와 상위 폴더로 도는 링크만 링크 그대로 둔다.
    private func resolve(_ names: [String], in dir: String, _ id: Int64, _ s: SFTPClient) async throws -> [Row] {
        var ancestors = Set<String>()
        var p = dir
        let root = rootPath ?? "/"
        while true {
            ancestors.insert(try await s.realpath(p))
            if p == root || p == "/" || p.isEmpty { break }
            p = (p as NSString).deletingLastPathComponent
        }
        let here = try await s.realpath(dir)
        let chain = ancestors
        return try await withThrowingTaskGroup(of: Row.self) { g in
            for n in names {
                let full = join(dir, n)
                g.addTask {
                    do {
                        let a = try await s.stat(full)
                        if a.isFile { return Self.row(id, n, a) }
                        if a.isDir {
                            let real = try await s.realpath(full)
                            let loops = chain.contains(real) || real == "/" || here.hasPrefix(real + "/")
                            if !loops { return Self.row(id, n, a) }
                        }
                    } catch SFTPError.connectionLost { throw SFTPError.connectionLost } catch {}
                    let t: String
                    do { t = try await s.readlink(full) } catch SFTPError.connectionLost { throw SFTPError.connectionLost } catch { t = "?" }
                    return Row(id: 0, parent: id, name: n, display: n, kind: .link, size: 0, mtime: 0, exec: false, link: t)
                }
            }
            var out: [Row] = []
            for try await r in g { out.append(r) }
            return out
        }
    }

    private func reconcile(_ id: Int64, _ found: [Row]) throws -> [Row] {
        // 맥은 대소문자를 구분하지 않으므로 README와 readme가 함께 있으면 뒤의 것에 번호를 붙여 보여 준다.
        var used = Set<String>()
        var fresh: [String: Row] = [:]
        for var r in found.sorted(by: { $0.name.unicodeScalars.lexicographicallyPrecedes($1.name.unicodeScalars) }) {
            var n = 2
            while !used.insert(r.display.precomposedStringWithCanonicalMapping.lowercased()).inserted {
                let ns = r.name as NSString
                r.display = ns.pathExtension.isEmpty ? "\(r.name) [\(n)]" : "\(ns.deletingPathExtension) [\(n)].\(ns.pathExtension)"
                n += 1
            }
            fresh[r.name] = r
        }
        let listed = try store.isListed(id)
        var changed = false
        let out: [Row] = try store.transaction {
            var out: [Row] = []
            for old in try store.children(id) {
                guard var r = fresh.removeValue(forKey: old.name), (r.kind == .dir) == (old.kind == .dir) else {
                    try store.delete(old.id, journal: true); changed = true
                    continue
                }
                r.id = old.id
                if !r.same(old) { try store.update(r); try store.journal(r.id, deleted: false); changed = true }
                out.append(r)
            }
            // 종류가 바뀐 항목(파일이 폴더로)은 위에서 지웠으므로 새 항목으로 다시 넣는다.
            let kept = Set(out.map(\.name))
            for r in found where !kept.contains(r.name) {
                var r = r
                r.display = fresh[r.name]?.display ?? r.display
                let n = try store.insert(r)
                if listed { try store.journal(n.id, deleted: false); changed = true }
                out.append(n)
            }
            return out
        }
        if changed { onChange() }
        return out
    }

    /// 열어 본 폴더들을 주기적으로 확인해, 서버에서 바뀐 내용을 Finder에 알린다.
    func poll(all: Bool) async {
        guard await connection.state == .connected, let dirs = try? store.listedDirs() else { return }
        var pick = dirs
        if !all {
            let recent = dirs.prefix(20)
            let old = dirs.dropFirst(20).sorted { lastPolled[$0, default: .distantPast] < lastPolled[$1, default: .distantPast] }.prefix(15)
            pick = Array(recent) + old
        }
        for d in pick {
            do { _ = try await refresh(d) } catch DriveError.unreachable { return } catch {}
        }
        try? store.trim()
    }

    // MARK: 전송

    /// 연결이 끊기면 다시 붙을 때까지 기다렸다가 이어서 한다. 취소되거나 로그인이 필요하면 멈춘다.
    private func resuming<T>(_ t: TransferCenter.ID, _ body: () async throws -> T) async throws -> T {
        var lost: Date?
        while true {
            try Task.checkCancellation()
            do {
                let r = try await body()
                return r
            } catch {
                try Task.checkCancellation()
                let e = translate(error)
                guard case DriveError.unreachable = e else { throw e }
                if await connection.state == .stopped { throw e }
                let since = lost ?? Date()
                lost = since
                if Date().timeIntervalSince(since) > 1800 { throw e }
                await transfers.waiting(t)
                try await Task.sleep(for: .seconds(2))
                if (try? await connection.sftp()) != nil { lost = nil }
            }
        }
    }

    /// 이어받은 파일은 양쪽의 SHA-256을 비교한다. 서버에 해시 도구가 없으면 크기 확인까지만 한다.
    private func matches(_ local: String, _ remote: String) async throws -> Bool {
        let q = shellQuote(remote)
        async let mine = Task.detached(priority: .utility) { try sha256(local) }.value
        let r = try await runProcess(connection.script, [config.host, "sha256sum < \(q) 2>/dev/null || shasum -a 256 < \(q)"])
        if r.code == 255 { throw SFTPError.connectionLost }
        let theirs = String(r.out.prefix(64))
        guard r.code == 0, theirs.count == 64, theirs.allSatisfy(\.isHexDigit) else { _ = try? await mine; return true }
        return try await mine == theirs.lowercased()
    }

    /// 큰 파일은 별도 채널로 보내서 전송 중에도 폴더 탐색이 느려지지 않게 한다.
    private func withChannel<T>(_ large: Bool, _ s: SFTPClient, _ body: (SFTPClient) async throws -> T) async throws -> T {
        guard large, let c = try? await connection.extraChannel() else { return try await body(s) }
        defer { c.close() }
        return try await body(c)
    }

    private func watch(_ t: TransferCenter.ID, _ total: Int64, _ progress: @escaping @Sendable (Double) -> Void, every: Double, _ size: @escaping @Sendable () async -> Int64?) -> Task<Void, Never> {
        let transfers = transfers
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(every))
                if Task.isCancelled { return }
                if let n = await size() { await transfers.update(t, n); progress(total > 0 ? min(1, Double(n) / Double(total)) : 1) }
            }
        }
    }

    private func fetch(_ id: Int64, _ progress: @escaping @Sendable (Double) -> Void) async throws -> IPCReply {
        guard let row0 = try store.row(id), row0.kind == .file else { throw DriveError.noSuchItem }
        let t = await transfers.begin(row0.display, server: config.name, upload: false, total: row0.size)
        do {
            var attempts = 0
            let reply: IPCReply = try await resuming(t) {
                let s = try await sftp()
                let remote = try path(id)
                let a = try await s.stat(remote)
                guard a.isFile, var row = try store.row(id) else { throw DriveError.noSuchItem }
                row.size = a.size; row.mtime = a.mtime
                let version = a.version
                let local = Paths.staging + "/down-\(config.id.prefix(8))-\(id)-\(version)"
                await transfers.setTotal(t, a.size)
                let g = a.size <= Self.smallFile ? smallGate : gate
                await g.enter()
                do {
                    let w = watch(t, a.size, progress, every: 0.4) {
                        localStat(local)?.size
                    }
                    defer { w.cancel() }
                    let start = try await withChannel(a.size > Self.smallFile, s) { try await $0.download(remote, to: local, size: a.size) }
                    if start > 0 {
                        await transfers.verifying(t)
                        if try await !matches(local, remote) { unlink(local); throw DriveError.unreachable("이어받은 내용이 원본과 달라 처음부터 다시 받습니다") }
                    }
                    await g.leave()
                } catch { await g.leave(); throw error }
                // 받는 동안 원격 파일이 바뀌었으면 섞인 내용일 수 있으므로 다시 맞춘다.
                let after = try await s.stat(remote)
                if after.version != version {
                    attempts += 1
                    if attempts < 8 { unlink(local); throw DriveError.unreachable("원격 파일이 바뀌어 다시 받습니다") }
                    throw DriveError.other("받는 동안 원격 파일이 계속 바뀌었습니다")
                }
                if let old = try store.row(id), !row.same(old) { try store.update(row); try store.journal(id, deleted: false); onChange() }
                Darwin.chmod(local, 0o600)
                return IPCReply(item: row.item, path: local)
            }
            await transfers.finish(t, nil)
            return reply
        } catch {
            await transfers.finish(t, error)
            throw translate(error)
        }
    }

    /// 임시 이름으로 올린 뒤 다 올라가면 한 번에 바꿔치기한다. 중간에 끊겨도 원래 파일은 그대로다.
    private func upload(_ local: String, to dest: String, replacing: Bool, mtime: Double?, exec: Bool?, display: String, _ progress: @escaping @Sendable (Double) -> Void) async throws -> FileAttrs {
        guard let st = localStat(local) else { throw DriveError.other("업로드할 파일을 읽을 수 없습니다") }
        let size = st.size
        let time = mtime ?? st.mtime
        let t = await transfers.begin(display, server: config.name, upload: true, total: size)
        do {
            // 같은 내용을 다시 시도하면 같은 임시 이름이 되어 이어 올릴 수 있다.
            var h: UInt64 = 0xcbf29ce484222325
            for b in "\(dest)|\(size)|\(Int64(time))".utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
            let part = join((dest as NSString).deletingLastPathComponent, ".sshdrive-\(String(h, radix: 16)).part")
            var renaming = false
            let a: FileAttrs = try await resuming(t) {
                let s = try await sftp()
                if renaming, let now = try? await s.stat(dest), now.size == size, now.mtime == Double(Int64(time)) { return now }
                let g = size <= Self.smallFile ? smallGate : gate
                await g.enter()
                do {
                    let w = watch(t, size, progress, every: 1) { (try? await s.stat(part))?.size }
                    defer { w.cancel() }
                    let large = size > Self.smallFile
                    let have: Int64 = large ? ((try? await s.stat(part))?.size ?? 0) : 0
                    let start = try await withChannel(large, s) { try await $0.upload(local, to: part, resume: have) }
                    if start > 0 {
                        await transfers.verifying(t)
                        if try await !matches(local, part) { try await s.remove(part); throw DriveError.unreachable("이어 올린 내용이 원본과 달라 처음부터 다시 올립니다") }
                    }
                    await g.leave()
                } catch { await g.leave(); throw error }
                guard try await s.stat(part).size == size else {
                    try? await s.remove(part)
                    throw DriveError.other("업로드한 크기가 맞지 않습니다")
                }
                var mode: UInt32 = 0o644
                var target = dest
                if replacing, let old = try? await s.stat(dest) {
                    mode = old.mode
                    target = try await s.realpath(dest) // 링크면 링크를 덮지 않고 원본 파일을 바꾼다
                }
                if let exec { mode = exec ? mode | 0o100 | (mode & 0o044) >> 2 : mode & ~0o111 }
                try? await s.chmod(part, mode)
                try await s.setTime(part, time)
                renaming = true
                if replacing { try await s.replace(part, target) } else { try await s.rename(part, target) }
                return try await s.stat(dest)
            }
            await transfers.finish(t, nil)
            return a
        } catch {
            await transfers.finish(t, error)
            throw error
        }
    }

    // MARK: 만들기, 고치기, 지우기

    private func create(_ r: IPCRequest, _ progress: @escaping @Sendable (Double) -> Void) async throws -> IPCReply {
        defer { if let p = r.path { unlink(p) } }
        let parent = try parseID(r.parent)
        if Self.excluded(r.name ?? "") { throw DriveError.excluded }
        let name = try checkName(r.name ?? "")
        let kind = r.kind ?? .file
        return try await mutate([parent]) {
            let s = try await sftp()
            guard try store.row(parent) != nil else { throw DriveError.noSuchItem }
            let dest = join(try path(parent), name)
            func save(_ a: FileAttrs, _ link: String? = nil) throws -> Row {
                var n = Self.row(parent, name, a)
                if link != nil { n.kind = .link; n.link = link; n.size = 0; n.mtime = 0; n.exec = false }
                if let old = try store.child(parent, name) {
                    n.id = old.id; n.display = old.display
                    try store.update(n)
                    return n
                }
                return try store.insert(n)
            }
            var existing: FileAttrs?
            do { existing = try await s.stat(dest) } catch SFTPError.noSuchFile { existing = nil }
            if let e = existing {
                if e.isDir && kind == .dir { return IPCReply(item: try save(e).item) }
                if e.isFile && kind == .file {
                    let same = r.path.map { localStat($0)?.size == e.size && Int64(r.mtime ?? 0) == Int64(e.mtime) } ?? false
                    // 응답이 유실되어 같은 업로드가 다시 온 경우, 또는 다시 가져오는 경우
                    if same || (r.path == nil && r.mayExist == true) { return IPCReply(item: try save(e).item) }
                }
                throw DriveError.collision(try save(e).item)
            }
            switch kind {
            case .dir:
                if r.mayExist == true && r.path == nil && r.mtime == nil { return IPCReply() }
                try await s.mkdir(dest)
                return IPCReply(item: try save(try await s.stat(dest)).item)
            case .link:
                try await s.symlink(target: r.link ?? "", at: dest)
                return IPCReply(item: try save(FileAttrs(), r.link ?? "").item)
            case .file:
                guard let local = r.path else { return IPCReply() } // 로컬에 내용이 없고 서버에도 없으면 사라진 항목
                let a = try await upload(local, to: dest, replacing: false, mtime: r.mtime, exec: r.exec, display: name, progress)
                return IPCReply(item: try save(a).item)
            }
        }
    }

    private func modify(_ r: IPCRequest, _ progress: @escaping @Sendable (Double) -> Void) async throws -> IPCReply {
        defer { if let p = r.path { unlink(p) } }
        let id = try parseID(r.id)
        guard id != Store.root, let start = try store.row(id) else { throw DriveError.noSuchItem }
        let newParent = try r.parent.map { try parseID($0) } ?? start.parent
        return try await mutate([start.parent, newParent]) {
            let s = try await sftp()
            var row = start
            let wantName = try r.name.map { try checkName($0) }
            let renamed = wantName != nil && wantName != start.display.precomposedStringWithCanonicalMapping
            if renamed || newParent != start.parent {
                // 원격 이름과 대응표가 어긋나는 짧은 순간에는 목록 갱신을 막는다.
                let dirs = [start.parent, newParent]
                for d in dirs { busy[d, default: 0] += 1 }
                defer { for d in dirs { busy[d, default: 1] -= 1 } }
                let from = try path(id)
                let name = renamed ? wantName! : start.name
                let to = join(try path(newParent), name)
                var source: FileAttrs?
                do { source = try await s.lstat(from) } catch SFTPError.noSuchFile { source = nil }
                var target: FileAttrs?
                do { target = try await s.lstat(to) } catch SFTPError.noSuchFile { target = nil }
                if source == nil && target == nil { throw DriveError.noSuchItem }
                if source != nil {
                    // 대소문자만 바꾸는 경우 맥 서버에서는 대상이 자기 자신으로 보인다.
                    let selfRename = newParent == start.parent && name.lowercased() == start.name.lowercased() && target?.version == source?.version
                    if target != nil && !selfRename { throw DriveError.collision(try store.child(newParent, name)?.item) }
                    if selfRename && target != nil { try await s.replace(from, to) } else { try await s.rename(from, to) }
                } // source가 없고 target만 있으면 지난번에 이미 옮겼고 응답만 유실된 것
                row.parent = newParent; row.name = name; row.display = name
                try store.update(row)
            }
            let dest = try path(id)
            if let local = r.path, row.kind == .file {
                var now: FileAttrs?
                do { now = try await s.stat(dest) } catch SFTPError.noSuchFile { now = nil }
                if let now, now.version != r.base {
                    let already = localStat(local)?.size == now.size && Int64(r.mtime ?? 0) == Int64(now.mtime)
                    if !already {
                        // 서버 쪽도 그사이 바뀌었다. 덮어쓰지 않고 내 수정본을 별도 파일로 올린다.
                        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
                        let ns = row.name as NSString
                        let ext = ns.pathExtension.isEmpty ? "" : "." + ns.pathExtension
                        let copy = "\(ns.deletingPathExtension) (충돌 \(f.string(from: Date())))\(ext)"
                        let a = try await upload(local, to: join(try path(row.parent), copy), replacing: false, mtime: r.mtime, exec: r.exec, display: copy, progress)
                        let n = try store.insert(Self.row(row.parent, copy, a))
                        try store.journal(n.id, deleted: false)
                        onChange()
                    }
                    row.size = now.size; row.mtime = now.mtime
                } else {
                    let a = try await upload(local, to: dest, replacing: now != nil, mtime: r.mtime, exec: r.exec, display: row.display, progress)
                    row.size = a.size; row.mtime = a.mtime; row.exec = a.mode & 0o100 != 0
                }
                try store.update(row)
            } else if row.kind == .file, r.exec != nil || r.mtime != nil {
                let a = try await s.stat(dest)
                if let e = r.exec, e != row.exec { try await s.chmod(dest, e ? a.mode | 0o100 | (a.mode & 0o044) >> 2 : a.mode & ~0o111); row.exec = e }
                // 서버 내용이 우리가 아는 것과 같을 때만 수정 시각을 바꾼다.
                if let m = r.mtime, a.version == row.contentVersion, Int64(m) != Int64(a.mtime) { try await s.setTime(dest, m); row.mtime = Double(Int64(m)) }
                try store.update(row)
            }
            return IPCReply(item: row.item)
        }
    }

    private func delete(_ id: Int64, recursive: Bool) async throws {
        guard id != Store.root else { throw DriveError.permission("최상위 폴더는 삭제할 수 없습니다") }
        guard let row = try store.row(id) else { return }
        try await mutate([row.parent]) {
            let s = try await sftp()
            let p = try path(id)
            let a: FileAttrs
            do { a = try await s.lstat(p) } catch SFTPError.noSuchFile { try store.delete(id, journal: false); return }
            if a.isDir && !recursive, try await !s.list(p).allSatisfy({ Self.excluded($0.name) }) { throw DriveError.notEmpty }
            let inTrash = try await isInTrash(p)
            if config.useTrash && !inTrash { try await trash(p, s) } else {
                try await removeTree(p, a, s)
                // 휴지통 안의 항목을 영구 삭제했으면 짝이 되는 복원 정보도 지운다.
                if case .xdg(let d) = systemTrash, (p as NSString).deletingLastPathComponent == d + "/files" {
                    try? await s.remove(d + "/info/" + (p as NSString).lastPathComponent + ".trashinfo")
                }
            }
            try store.delete(id, journal: false)
        }
    }

    private enum SystemTrash { case xdg(String), mac(String), none }

    /// 서버 운영체제가 원래 쓰는 휴지통. Linux는 freedesktop 표준 위치, macOS는 ~/.Trash.
    private func findSystemTrash() async throws -> SystemTrash {
        if let t = systemTrash { return t }
        // 로그인 셸이 fish 같은 것이어도 되도록 sh로 감싼다.
        let r = try await runProcess(connection.script, [config.host, #"sh -c 'uname -s; echo "${XDG_DATA_HOME:-$HOME/.local/share}"; echo "$HOME"'"#])
        if r.code == 255 { throw SFTPError.connectionLost }
        let l = r.out.split(whereSeparator: \.isNewline).map(String.init)
        var t = SystemTrash.none
        if r.code == 0, l.count == 3, l[1].hasPrefix("/"), l[2].hasPrefix("/") {
            // 항목 경로는 링크를 푼 실제 경로이므로 휴지통 경로도 같은 형태로 맞춘다.
            let s = try await sftp()
            let base = l[0] == "Darwin" ? l[2] : l[1]
            let real = (try? await s.realpath(base)) ?? base
            t = l[0] == "Darwin" ? .mac(join(real, ".Trash")) : .xdg(join(real, "Trash"))
        }
        systemTrash = t
        return t
    }

    /// 이미 휴지통 안에 있는 항목인지. 휴지통 안에서 지우면 영구 삭제한다.
    private func isInTrash(_ p: String) async throws -> Bool {
        if p.split(separator: "/").contains(where: { $0 == Self.trashName }) { return true }
        switch try await findSystemTrash() {
        case .xdg(let d): return p.hasPrefix(d + "/files/")
        case .mac(let d): return p.hasPrefix(d + "/")
        case .none: return false
        }
    }

    private func makeDirs(_ p: String, _ s: SFTPClient) async throws {
        if (try? await s.stat(p)) != nil { return }
        try await makeDirs((p as NSString).deletingLastPathComponent, s)
        try await s.mkdir(p)
        try? await s.chmod(p, 0o700)
    }

    private func numbered(_ name: String, _ n: Int) -> String {
        if n == 1 { return name }
        let ns = name as NSString
        return ns.pathExtension.isEmpty ? "\(name) \(n)" : "\(ns.deletingPathExtension) \(n).\(ns.pathExtension)"
    }

    private func moveToSystemTrash(_ p: String, _ s: SFTPClient) async throws {
        let name = (p as NSString).lastPathComponent
        switch try await findSystemTrash() {
        case .none: throw SFTPError.failure("서버의 휴지통을 찾을 수 없습니다")
        case .mac(let d):
            for n in 1...1000 {
                let to = join(d, numbered(name, n))
                do { _ = try await s.lstat(to); continue } catch SFTPError.noSuchFile {}
                return try await s.rename(p, to)
            }
        case .xdg(let d):
            try await makeDirs(d + "/files", s)
            try await makeDirs(d + "/info", s)
            var ok = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..."\u{7F}"))
            ok.insert(charactersIn: "/-_.~")
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            let info = Data("[Trash Info]\nPath=\(p.addingPercentEncoding(withAllowedCharacters: ok) ?? p)\nDeletionDate=\(f.string(from: Date()))\n".utf8)
            for n in 1...1000 {
                let slot = numbered(name, n)
                let record = d + "/info/" + slot + ".trashinfo", to = d + "/files/" + slot
                do { _ = try await s.lstat(to); continue } catch SFTPError.noSuchFile {}
                do { _ = try await s.lstat(record); continue } catch SFTPError.noSuchFile {}
                // 복원 정보를 먼저 남기고 옮긴다. 옮기지 못하면 정보도 지운다.
                try await s.createExclusive(record, info)
                do { return try await s.rename(p, to) } catch { try? await s.remove(record); throw error }
            }
        }
        throw SFTPError.failure("휴지통에 같은 이름이 너무 많습니다")
    }

    /// 서버의 휴지통으로 옮긴다. 다른 디스크이거나 권한이 없어 옮길 수 없으면 앱 전용 폴더(홈, 그다음 같은 폴더)를 쓴다.
    /// 영구 삭제로 넘어가지는 않는다.
    private func trash(_ p: String, _ s: SFTPClient) async throws {
        do { return try await moveToSystemTrash(p, s) } catch SFTPError.connectionLost { throw SFTPError.connectionLost } catch {
            log.info("서버 휴지통을 쓸 수 없어 전용 폴더로 옮깁니다")
        }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        let name = (p as NSString).lastPathComponent
        var last: Error = SFTPError.failure("휴지통으로 옮길 수 없습니다")
        for base in [homePath ?? "", (p as NSString).deletingLastPathComponent] where !base.isEmpty {
            let bin = join(base, Self.trashName)
            let slot = bin + "/" + f.string(from: Date()) + " " + String(UUID().uuidString.prefix(4))
            do {
                if (try? await s.stat(bin)) == nil { try await s.mkdir(bin); try? await s.chmod(bin, 0o700) }
                try await s.mkdir(slot)
                do { try await s.rename(p, slot + "/" + name); return } catch { try? await s.rmdir(slot); throw error }
            } catch SFTPError.connectionLost { throw SFTPError.connectionLost } catch { last = error }
        }
        throw last
    }

    /// 심볼릭 링크는 따라가지 않고 링크만 지운다.
    private func removeTree(_ p: String, _ a: FileAttrs, _ s: SFTPClient) async throws {
        guard a.isDir else { return try await s.remove(p) }
        for e in try await s.list(p) { try await removeTree(join(p, e.name), e.attrs, s) }
        try await s.rmdir(p)
    }
}
