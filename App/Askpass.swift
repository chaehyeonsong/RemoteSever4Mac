import AppKit
import Security

enum Keychain {
    private static let service = "SSHDrive"
    private static func base(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }
    static func get(_ account: String) -> String? {
        var q = base(account); q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ account: String, _ value: String) {
        let d = Data(value.utf8)
        if SecItemUpdate(base(account) as CFDictionary, [kSecValueData: d] as CFDictionary) == errSecItemNotFound {
            var q = base(account); q[kSecValueData] = d; q[kSecAttrLabel] = "SSHDrive"
            SecItemAdd(q as CFDictionary, nil)
        }
    }
    static func delete(_ account: String) { SecItemDelete(base(account) as CFDictionary) }
}

/// 비밀번호, 키 암호, OTP, 호스트 키 확인 창. 답은 표준 출력으로 ssh에만 전달된다.
enum Askpass {
    static func run(attemptFile: String) -> Never {
        let env = ProcessInfo.processInfo.environment
        let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
        let server = env["SSHDRIVE_NAME"] ?? "서버", id = env["SSHDRIVE_ID"] ?? ""
        let history = (try? String(contentsOfFile: attemptFile, encoding: .utf8)) ?? ""
        func note(_ s: String) { try? (history + s + "\n").write(toFile: attemptFile, atomically: true, encoding: .utf8) }
        func answer(_ s: String) -> Never { FileHandle.standardOutput.write(Data((s + "\n").utf8)); exit(0) }
        func cancel() -> Never { note("cancelled"); exit(1) }

        if history.contains("cancelled") { exit(1) }
        // 보안 키를 터치하라는 안내처럼 답이 필요 없는 경우
        if env["SSH_ASKPASS_PROMPT"] == "none" { exit(0) }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let alert = NSAlert()
        let low = prompt.lowercased()

        if low.contains("yes/no") || env["SSH_ASKPASS_PROMPT"] == "confirm" {
            alert.messageText = "\(server)에 처음 접속합니다"
            alert.informativeText = "서버의 지문이 맞는지 확인하세요.\n\n" + prompt
            alert.addButton(withTitle: "취소")
            alert.addButton(withTitle: "신뢰하고 연결")
            app.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertSecondButtonReturn { answer("yes") }
            cancel()
        }

        let otp = ["one-time", "otp", "verification", "passcode", "token", "duo"].contains { low.contains($0) }
        let kind = otp ? "otp" : low.contains("passphrase") ? "passphrase" : low.contains("password") ? "password" : "other"
        let canSave = kind == "password" || kind == "passphrase"
        let account = kind == "passphrase" ? id + ":passphrase" : id
        let retry = history.contains(kind)
        if canSave, !retry, let saved = Keychain.get(account) { note(kind); answer(saved) }

        alert.messageText = "\(server) 로그인"
        alert.informativeText = (retry && canSave ? "입력했거나 저장된 값이 맞지 않습니다. 다시 입력하세요.\n\n" : "") + prompt
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "취소")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: canSave ? 28 : 0, width: 280, height: 24))
        let save = NSButton(checkboxWithTitle: "키체인에 저장", target: nil, action: nil)
        save.frame = NSRect(x: 0, y: 0, width: 280, height: 20)
        save.state = .on
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: canSave ? 52 : 24))
        box.addSubview(field)
        if canSave { box.addSubview(save) }
        alert.accessoryView = box
        alert.window.initialFirstResponder = field
        app.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { cancel() }
        note(kind)
        if canSave && save.state == .on { Keychain.set(account, field.stringValue) }
        answer(field.stringValue)
    }
}
