import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) { AppModel.shared.start() }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { AppModel.shared.showWindow(); return true }
    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in await AppModel.shared.stop(); s.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

struct SSHDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @StateObject private var transfers = AppModel.shared.transfers

    var body: some Scene {
        MenuBarExtra {
            MenuPanel().environmentObject(model).environmentObject(transfers)
        } label: {
            Image(systemName: transfers.active.isEmpty ? "externaldrive.connected.to.line.below" : "arrow.up.arrow.down.circle.fill")
        }
        .menuBarExtraStyle(.window)
    }
}

extension ConnState {
    var color: Color {
        switch self {
        case .connected: .green
        case .connecting, .retrying: .orange
        case .needsAuth: .red
        case .stopped: .gray
        }
    }
    var text: String {
        switch self {
        case .connected: "연결됨"
        case .connecting: "연결 중…"
        case .retrying(let m): "다시 연결 중: \(m)"
        case .needsAuth(let m): m
        case .stopped: "연결 해제됨"
        }
    }
}

struct MenuPanel: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var transfers: TransferCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.servers.isEmpty { Text("등록된 서버가 없습니다").foregroundStyle(.secondary) }
            ForEach(model.servers) { s in ServerRow(server: s) }
            if !transfers.items.isEmpty {
                Divider()
                HStack {
                    Text("전송").font(.headline)
                    Spacer()
                    Button("완료 항목 지우기") { transfers.clearFinished() }.buttonStyle(.link).font(.caption)
                }
                ScrollView {
                    VStack(spacing: 8) { ForEach(transfers.items) { TransferRow(t: $0) } }
                }
                .frame(height: min(CGFloat(transfers.items.count) * 46, 230))
            }
            if let m = model.message {
                Divider()
                HStack(alignment: .top) {
                    Text(m).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    Button { model.message = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
            }
            Divider()
            Toggle("로그인할 때 자동으로 실행", isOn: Binding(get: { model.loginItem }, set: { model.loginItem = $0 }))
            HStack {
                Button("서버 관리…") { model.showWindow() }
                Button("새로고침") { model.refreshNow() }.help("열어 본 폴더의 변경 사항을 지금 확인합니다")
                Spacer()
                Button("종료") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 350)
        .task { await model.refreshEnabled() }
    }
}

struct ServerRow: View {
    @EnvironmentObject var model: AppModel
    let server: ServerConfig
    var body: some View {
        let st = model.states[server.id] ?? .stopped
        HStack(spacing: 8) {
            Circle().fill(st.color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(server.name).fontWeight(.medium)
                Text(model.enabled[server.id] == false ? "Finder에서 '활성화'를 눌러야 합니다" : st.text)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            switch st {
            case .stopped: Button("연결") { model.setConnected(server, true) }
            case .needsAuth: Button("다시 로그인") { model.setConnected(server, true) }
            default: Button { model.setConnected(server, false) } label: { Image(systemName: "eject") }.help("연결 해제")
            }
            Button { model.openInFinder(server) } label: { Image(systemName: "folder") }.help("Finder에서 열기")
        }
    }
}

struct TransferRow: View {
    let t: TransferCenter.Transfer
    private func bytes(_ n: Int64) -> String { n.formatted(.byteCount(style: .file)) }
    private var status: String {
        if let e = t.error { return e }
        if t.finished != nil { return "완료, \(bytes(t.total))" }
        if t.verifying { return "원본과 같은지 확인하는 중…" }
        if t.waiting { return "연결을 기다리는 중 (\(bytes(t.done))까지 보관됨)" }
        var s = "\(bytes(t.done)) / \(bytes(t.total))"
        if t.speed > 0 {
            s += ", \(bytes(Int64(t.speed)))/초"
            let left = Double(t.total - t.done) / t.speed
            if left > 1, left < 360000 { s += ", " + Duration.seconds(left).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)) + " 남음" }
        }
        return s
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: t.error != nil ? "exclamationmark.triangle.fill" : t.finished != nil ? "checkmark.circle.fill" : t.upload ? "arrow.up" : "arrow.down")
                    .foregroundStyle(t.error != nil ? .red : t.finished != nil ? .green : .accentColor)
                Text(t.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(t.server).font(.caption).foregroundStyle(.secondary)
            }
            if t.finished == nil { ProgressView(value: t.fraction) }
            Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct ServersView: View {
    @EnvironmentObject var model: AppModel
    @State private var selection: String?
    @State private var draft = ServerConfig()
    @State private var confirming = false
    @State private var working = false

    private var isNew: Bool { !model.servers.contains { $0.id == draft.id } }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                List(model.servers, selection: $selection) { s in
                    HStack {
                        Circle().fill((model.states[s.id] ?? .stopped).color).frame(width: 8, height: 8)
                        Text(s.name)
                    }.tag(s.id)
                }
                Divider()
                Button { selection = nil; draft = ServerConfig() } label: { Label("새 서버", systemImage: "plus").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderless).padding(8)
            }
            .frame(minWidth: 160, idealWidth: 180, maxWidth: 240)
            form.frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 620, minHeight: 430)
        .onChange(of: selection) { _, id in if let s = model.servers.first(where: { $0.id == id }) { draft = s } }
        .confirmationDialog("'\(draft.name)' 서버를 제거할까요?", isPresented: $confirming) {
            Button("제거", role: .destructive) { let s = draft; run { if await model.remove(s) { draft = ServerConfig(); selection = nil } } }
        } message: { Text("Finder의 위치와 이 맥에 내려받은 사본이 지워집니다. 서버의 파일은 그대로 남습니다.") }
    }

    private func run(_ f: @escaping @MainActor () async -> Void) { working = true; Task { await f(); working = false } }

    private var form: some View {
        VStack(alignment: .leading) {
            Form {
                Section(isNew ? "새 서버" : "서버 설정") {
                    TextField("이름", text: $draft.name, prompt: Text("Finder에 보일 이름"))
                    HStack {
                        TextField("호스트", text: $draft.host, prompt: Text("192.168.0.10 또는 별칭"))
                        let aliases = AppModel.sshAliases()
                        if !aliases.isEmpty {
                            Menu("ssh config") {
                                ForEach(aliases, id: \.self) { a in Button(a) { draft.host = a; if draft.name.isEmpty { draft.name = a } } }
                            }.fixedSize()
                        }
                    }
                    TextField("사용자", text: $draft.user, prompt: Text("비워 두면 ssh 설정을 따름"))
                    TextField("포트", value: $draft.port, format: .number.grouping(.never), prompt: Text("비워 두면 ssh 설정을 따름"))
                    TextField("키 파일", text: $draft.identityFile, prompt: Text("비워 두면 ssh 설정을 따름"))
                }
                Section {
                    TextField("시작 폴더", text: $draft.rootPath, prompt: Text("비워 두면 홈 폴더"))
                    Toggle("삭제하면 서버의 휴지통으로 옮기기", isOn: $draft.useTrash)
                    if !draft.useTrash { Text("삭제한 파일을 복구할 수 없습니다.").font(.caption).foregroundStyle(.red) }
                }
            }
            .formStyle(.grouped)
            if let m = model.message { Text(m).font(.caption).foregroundStyle(.red).padding(.horizontal, 20).textSelection(.enabled) }
            if !isNew, model.enabled[draft.id] == false {
                Label("Finder에서 열어 '활성화' 버튼을 눌러야 파일이 보입니다.", systemImage: "hand.tap").font(.callout).padding(.horizontal, 20)
            }
            HStack {
                if !isNew {
                    Button("제거…", role: .destructive) { confirming = true }
                    Button("Finder에서 열기") { model.openInFinder(draft) }
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                let problem = model.validate(draft)
                if let problem, !draft.name.isEmpty || !draft.host.isEmpty { Text(problem).font(.caption).foregroundStyle(.secondary) }
                Button(isNew ? "추가" : "저장") {
                    var s = draft
                    s.name = s.name.trimmingCharacters(in: .whitespaces)
                    run {
                        await model.upsert(s)
                        if let n = model.servers.first(where: { $0.name == s.name }) { selection = n.id; draft = n }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil || working)
            }
            .padding([.horizontal, .bottom], 20)
        }
    }
}
