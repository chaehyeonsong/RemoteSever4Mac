import FileProvider

/// 아직 서버로 보내지 못한 항목이 있는지 확인한다. 없다고 확실히 확인될 때만 false.
/// 미전송 목록(enumeratorForPendingItems)은 늦게 갱신되므로 그것만으로 판단하면 안 된다.
final class PendingCheck: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var found = false
    private var waiter: CheckedContinuation<Bool, Never>?
    private var enumerator: NSFileProviderEnumerator?

    static func hasPending(_ d: NSFileProviderDomain) async -> Bool {
        guard let all = try? await NSFileProviderManager.domains() else { return true }
        // 등록되어 있지 않거나 활성화된 적이 없으면 파일도 없다.
        guard let live = all.first(where: { $0.identifier == d.identifier }), live.userEnabled else { return false }
        guard let m = NSFileProviderManager(for: d) else { return true }
        // 1단계: 지금까지의 로컬 변경이 모두 서버에 반영될 때까지 기다린다. 끊겨 있으면 실패하거나 시간이 넘는다.
        let settle = PendingCheck()
        let unsettled = await withCheckedContinuation { k in
            settle.waiter = k
            m.waitForChanges(below: .rootContainer) { e in settle.finish(e != nil) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { settle.finish(true) }
        }
        if unsettled { return true }
        // 2단계: 그래도 미전송 목록에 남은 것이 있는지 본다.
        let c = PendingCheck()
        return await withCheckedContinuation { k in
            c.waiter = k
            let e = m.enumeratorForPendingItems()
            c.enumerator = e
            e.enumerateItems(for: c, startingAt: NSFileProviderPage(Data()))
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { c.finish(true) }
        }
    }
    private func finish(_ v: Bool) {
        let w: CheckedContinuation<Bool, Never>? = lock.withLock { defer { waiter = nil }; return waiter }
        w?.resume(returning: v)
    }
    func didEnumerate(_ items: [NSFileProviderItemProtocol]) { 
        // macOS가 만드는 휴지통 폴더 자체와, 원래 올리지 않는 .DS_Store는 미전송으로 치지 않는다.
        if items.contains(where: { $0.itemIdentifier != .trashContainer && $0.filename != ".DS_Store" }) { lock.withLock { found = true } }
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { finish(lock.withLock { found } || nextPage != nil) }
    func finishEnumeratingWithError(_ error: Error) { finish(true) }
}
