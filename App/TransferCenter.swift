import Foundation

/// 화면에 보여 줄 전송 목록.
@MainActor
final class TransferCenter: ObservableObject {
    typealias ID = UUID
    struct Transfer: Identifiable {
        let id = UUID()
        let name: String, server: String
        let upload: Bool
        var total: Int64
        var done: Int64 = 0
        var speed = 0.0
        var waiting = false
        var verifying = false
        var error: String?
        var finished: Date?
        var stamp = Date()
        var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    }
    @Published private(set) var items: [Transfer] = []
    nonisolated init() {}

    var active: [Transfer] { items.filter { $0.finished == nil } }

    func begin(_ name: String, server: String, upload: Bool, total: Int64) -> ID {
        let t = Transfer(name: name, server: server, upload: upload, total: total)
        items.insert(t, at: 0)
        return t.id
    }
    private func change(_ id: ID, _ f: (inout Transfer) -> Void) { if let i = items.firstIndex(where: { $0.id == id }) { f(&items[i]) } }
    func setTotal(_ id: ID, _ n: Int64) { change(id) { $0.total = n; $0.waiting = false } }
    func waiting(_ id: ID) { change(id) { $0.waiting = true; $0.verifying = false; $0.speed = 0 } }
    func verifying(_ id: ID) { change(id) { $0.verifying = true } }
    func update(_ id: ID, _ n: Int64) {
        change(id) {
            let now = Date(), dt = now.timeIntervalSince($0.stamp)
            // 이어받기 시작점은 속도에 넣지 않는다.
            if $0.done > 0, dt > 0.1, n >= $0.done { let v = Double(n - $0.done) / dt; $0.speed = $0.speed == 0 ? v : $0.speed * 0.7 + v * 0.3 }
            $0.done = n; $0.stamp = now; $0.waiting = false
        }
    }
    func finish(_ id: ID, _ e: Error?) {
        change(id) {
            $0.finished = Date(); $0.speed = 0; $0.waiting = false; $0.verifying = false
            if let e { $0.error = e is CancellationError ? "취소됨" : (e as? DriveError)?.text ?? "실패" } else { $0.done = $0.total }
        }
        let old = items.filter { $0.finished != nil }.dropFirst(30).map(\.id)
        if !old.isEmpty { items.removeAll { old.contains($0.id) } }
    }
    func clearFinished() { items.removeAll { $0.finished != nil } }
}
