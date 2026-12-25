import AppKit
import SwiftUI

// ssh가 비밀번호를 물을 때 이 실행 파일을 SSH_ASKPASS로 다시 부른다.
if let attempt = ProcessInfo.processInfo.environment["SSHDRIVE_ASKPASS"] {
    Askpass.run(attemptFile: attempt)
} else {
    SSHDriveApp.main()
}
