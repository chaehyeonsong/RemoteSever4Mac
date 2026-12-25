import FileProvider
import Foundation
import UniformTypeIdentifiers

/// Finder와 앱 사이를 잇는 얇은 층. 실제 일은 모두 앱의 엔진이 한다.
final class ProviderItem: NSObject, NSFileProviderItem {
    let r: RemoteItem
    private let title: String?
    init(_ r: RemoteItem, title: String? = nil) { self.r = r; self.title = title }

    static func identifier(_ key: String) -> NSFileProviderItemIdentifier { key == "root" ? .rootContainer : .init(key) }
    static func key(_ id: NSFileProviderItemIdentifier) -> String { id == .rootContainer ? "root" : id.rawValue }

    var itemIdentifier: NSFileProviderItemIdentifier { Self.identifier(r.id) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { r.id == "root" ? .rootContainer : Self.identifier(r.parent) }
    var filename: String { r.id == "root" ? (title ?? "SSHDrive") : r.name }
    var contentType: UTType {
        let ext = (r.name as NSString).pathExtension
        switch r.kind {
        case .link: return .symbolicLink
        case .dir:
            if !ext.isEmpty, let t = UTType(filenameExtension: ext, conformingTo: .package), t.isDeclared { return t }
            return .folder
        case .file:
            if !ext.isEmpty, let t = UTType(filenameExtension: ext, conformingTo: .data) { return t }
            return .data
        }
    }
    var capabilities: NSFileProviderItemCapabilities {
        if r.id == "root" { return [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems] }
        // allowsTrashing을 주지 않으면 Finder가 삭제 전에 확인 창을 띄운다.
        var c: NSFileProviderItemCapabilities = [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
        if r.kind == .dir { c.formUnion([.allowsContentEnumerating, .allowsAddingSubItems]) }
        return c
    }
    var itemVersion: NSFileProviderItemVersion { .init(contentVersion: Data(r.contentVersion.utf8), metadataVersion: Data(String(r.metadataVersion.hashValueStable).utf8)) }
    var documentSize: NSNumber? { r.kind == .file ? NSNumber(value: r.size) : nil }
    var contentModificationDate: Date? { r.mtime > 0 ? Date(timeIntervalSince1970: r.mtime) : nil }
    var creationDate: Date? { contentModificationDate }
    var symlinkTargetPath: String? { r.kind == .link ? r.link : nil }
    var fileSystemFlags: NSFileProviderFileSystemFlags {
        r.exec || r.kind == .dir ? [.userReadable, .userWritable, .userExecutable] : [.userReadable, .userWritable]
    }
}

private extension String {
    /// 버전 값은 128바이트 제한이 있어 긴 이름을 그대로 쓸 수 없다.
    var hashValueStable: UInt64 { utf8.reduce(0xcbf29ce484222325) { ($0 ^ UInt64($1)) &* 0x100000001b3 } }
}

private func providerError(_ e: Error, _ id: NSFileProviderItemIdentifier? = nil) -> NSError {
    func with(_ c: NSFileProviderError.Code, _ m: String) -> NSError {
        NSError(domain: NSFileProviderErrorDomain, code: c.rawValue, userInfo: [NSLocalizedDescriptionKey: m])
    }
    guard let d = e as? DriveError else { return e as NSError }
    switch d {
    case .noSuchItem: return id.map { NSError.fileProviderErrorForNonExistentItem(withIdentifier: $0) as NSError } ?? with(.noSuchItem, d.text)
    case .unreachable(let m): return with(.serverUnreachable, m)
    case .auth(let m): return with(.notAuthenticated, m)
    case .collision(let i): return i.map { NSError.fileProviderErrorForCollision(with: ProviderItem($0)) as NSError } ?? with(.filenameCollision, d.text)
    case .notEmpty: return with(.directoryNotEmpty, d.text)
    case .excluded: return with(.excludedFromSync, d.text)
    case .expired: return with(.syncAnchorExpired, d.text)
    case .permission(let m): return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: [NSLocalizedDescriptionKey: m])
    case .other(let m): return with(.cannotSynchronize, m)
    }
}

final class ProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let domain: String
    private let id: NSFileProviderItemIdentifier
    private var calls: [IPCCall] = []
    private let lock = NSLock()

    init(domain: String, id: NSFileProviderItemIdentifier) { self.domain = domain; self.id = id }

    private func call() -> IPCCall { let c = IPCCall(); lock.withLock { calls.append(c) }; return c }
    func invalidate() { lock.withLock { calls.forEach { $0.cancel() }; calls = [] } }

    func enumerateItems(for o: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if id == .workingSet { return o.finishEnumerating(upTo: nil) }
        call().run(IPCRequest(op: .list, domain: domain, id: ProviderItem.key(id))) { r in
            switch r {
            case .success(let v):
                let all = (v.items ?? []).map { ProviderItem($0) }
                var i = 0
                while i < all.count { o.didEnumerate(Array(all[i..<min(i + 200, all.count)])); i += 200 }
                o.finishEnumerating(upTo: nil)
            case .failure(let e): o.finishEnumeratingWithError(providerError(e, self.id))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        call().run(IPCRequest(op: .anchor, domain: domain)) { r in
            completionHandler((try? r.get().anchor).map { NSFileProviderSyncAnchor(Data($0.utf8)) })
        }
    }

    func enumerateChanges(for o: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        call().run(IPCRequest(op: .changes, domain: domain, anchor: String(decoding: anchor.rawValue, as: UTF8.self))) { r in
            switch r {
            case .success(let v):
                var items = v.items ?? []
                if self.id != .workingSet { items = items.filter { $0.parent == ProviderItem.key(self.id) } }
                if !items.isEmpty { o.didUpdate(items.map { ProviderItem($0) }) }
                if let d = v.deleted, !d.isEmpty { o.didDeleteItems(withIdentifiers: d.map(ProviderItem.identifier)) }
                o.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(Data((v.anchor ?? "").utf8)), moreComing: v.more ?? false)
            case .failure(let e): o.finishEnumeratingWithError(providerError(e))
            }
        }
    }
}

final class ProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain
    private var dom: String { domain.identifier.rawValue }

    required init(domain: NSFileProviderDomain) { self.domain = domain }
    func invalidate() {}

    private func start(_ r: IPCRequest, _ done: @escaping (Result<IPCReply, Error>) -> Void) -> Progress {
        let p = Progress(totalUnitCount: 1000)
        let c = IPCCall()
        p.cancellationHandler = { c.cancel() }
        c.run(r, progress: { f in p.completedUnitCount = Int64(min(f, 0.999) * 1000) }) { r in
            p.completedUnitCount = 1000
            done(r)
        }
        return p
    }
    private func wrap(_ r: RemoteItem?) -> ProviderItem? { r.map { ProviderItem($0, title: domain.displayName) } }

    func item(for id: NSFileProviderItemIdentifier, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        // 최상위 항목은 앱이 꺼져 있어도 답할 수 있어야 Finder 위치가 유지된다.
        if id == .rootContainer {
            completionHandler(ProviderItem(RemoteItem(id: "root", parent: "root", name: "", kind: .dir, size: 0, mtime: 0, exec: false, link: nil, contentVersion: "d", metadataVersion: "root"), title: domain.displayName), nil)
            return Progress()
        }
        if id == .trashContainer || id == .workingSet {
            completionHandler(nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: id))
            return Progress()
        }
        return start(IPCRequest(op: .item, domain: dom, id: id.rawValue)) { r in
            switch r {
            case .success(let v): completionHandler(self.wrap(v.item), nil)
            case .failure(let e): completionHandler(nil, providerError(e, id))
            }
        }
    }

    func fetchContents(for id: NSFileProviderItemIdentifier, version: NSFileProviderItemVersion?, request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        start(IPCRequest(op: .fetch, domain: dom, id: id.rawValue)) { r in
            do {
                let v = try r.get()
                guard let p = v.path, let m = NSFileProviderManager(for: self.domain) else { throw DriveError.other("내려받은 파일을 찾을 수 없습니다") }
                let u = try m.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
                try FileManager.default.moveItem(at: URL(fileURLWithPath: p), to: u)
                completionHandler(u, self.wrap(v.item), nil)
            } catch { completionHandler(nil, nil, providerError(error, id)) }
        }
    }

    /// macOS가 준 파일은 앱이 읽을 수 없으므로 공용 폴더에 복제한다. 같은 APFS 볼륨이라 용량을 더 쓰지 않는다.
    private func stage(_ u: URL?) throws -> String? {
        guard let u else { return nil }
        let p = Paths.staging + "/up-" + UUID().uuidString
        try FileManager.default.copyItem(at: u, to: URL(fileURLWithPath: p))
        return p
    }

    func createItem(basedOn t: NSFileProviderItem, fields: NSFileProviderItemFields, contents: URL?, options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        do {
            let type = t.contentType ?? .data
            let kind: RemoteItem.Kind = type.conforms(to: .symbolicLink) ? .link : type.conforms(to: .directory) ? .dir : .file
            let may = options.contains(.mayAlreadyExist)
            // 빈 파일이나 메타데이터만 있는 새 파일도 만들 수 있어야 한다.
            var path = kind == .file ? try stage(contents) : nil
            if kind == .file, path == nil, !may {
                path = Paths.staging + "/up-" + UUID().uuidString
                FileManager.default.createFile(atPath: path!, contents: nil)
            }
            let r = IPCRequest(op: .create, domain: dom, parent: ProviderItem.key(t.parentItemIdentifier), name: t.filename, kind: kind, path: path,
                               link: kind == .link ? (t.symlinkTargetPath ?? nil) : nil, mtime: kind == .file ? (t.contentModificationDate ?? nil)?.timeIntervalSince1970 : nil,
                               exec: kind == .file && fields.contains(.fileSystemFlags) ? t.fileSystemFlags?.contains(.userExecutable) : nil, mayExist: may)
            return start(r) { r in
                switch r {
                case .success(let v): completionHandler(self.wrap(v.item), [], false, nil)
                case .failure(let e): completionHandler(nil, [], false, providerError(e))
                }
            }
        } catch {
            completionHandler(nil, [], false, providerError(error))
            return Progress()
        }
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion: NSFileProviderItemVersion, changedFields f: NSFileProviderItemFields, contents: URL?, options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        do {
            if f.contains(.parentItemIdentifier), item.parentItemIdentifier == .trashContainer { throw CocoaError(.featureUnsupported) }
            var r = IPCRequest(op: .modify, domain: dom, id: ProviderItem.key(item.itemIdentifier))
            if f.contains(.filename) { r.name = item.filename }
            if f.contains(.parentItemIdentifier) { r.parent = ProviderItem.key(item.parentItemIdentifier) }
            if f.contains(.contents) { r.path = try stage(contents) }
            if f.contains(.contentModificationDate) || f.contains(.contents) { r.mtime = (item.contentModificationDate ?? nil)?.timeIntervalSince1970 }
            if f.contains(.fileSystemFlags) { r.exec = item.fileSystemFlags?.contains(.userExecutable) }
            r.base = String(decoding: baseVersion.contentVersion, as: UTF8.self)
            return start(r) { res in
                switch res {
                case .success(let v):
                    // 서버 쪽 내용이 우리가 올린 것과 다르면(충돌) 서버 내용을 다시 받는다.
                    let got = v.item?.contentVersion
                    let mine = (item.documentSize ?? nil).map { "\($0.int64Value)-\(Int64(r.mtime ?? 0))" }
                    completionHandler(self.wrap(v.item), [], r.path != nil && r.mtime != nil && mine != nil && got != mine, nil)
                case .failure(let e): completionHandler(nil, [], false, providerError(e, item.itemIdentifier))
                }
            }
        } catch {
            completionHandler(nil, [], false, providerError(error))
            return Progress()
        }
    }

    func deleteItem(identifier id: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion, options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest, completionHandler: @escaping (Error?) -> Void) -> Progress {
        start(IPCRequest(op: .delete, domain: dom, id: id.rawValue, recursive: options.contains(.recursive))) { r in
            switch r {
            case .success: completionHandler(nil)
            case .failure(DriveError.noSuchItem): completionHandler(nil)
            case .failure(let e): completionHandler(providerError(e, id))
            }
        }
    }

    func enumerator(for id: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        if id == .trashContainer { throw CocoaError(.featureUnsupported) }
        return ProviderEnumerator(domain: dom, id: id)
    }
}
