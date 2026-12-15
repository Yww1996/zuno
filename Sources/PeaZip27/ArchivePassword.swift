import AppKit

/// Only explicit user operations may ask for credentials. Image previews and
/// command-line diagnostics never open an alert. No passwords on disk or in argv.
enum ArchivePassword {
    typealias Prompt = (URL, Bool) -> String?
    @TaskLocal static var prompt: Prompt?
    @TaskLocal private static var attempt: (URL, String)?

    private final class Session: @unchecked Sendable {
        let lock = NSLock()
        var archive: URL?
        var value: String?
    }
    private static let session = Session()

    static func browsing(_ archive: URL?) {
        session.lock.withLock {
            session.archive = archive
            session.value = nil
        }
    }

    static func input(for archive: URL) -> String? {
        if let attempt, attempt.0 == archive { return attempt.1 }
        return session.lock.withLock { session.archive == archive ? session.value : nil }
    }

    static func read(_ archive: URL, operation: () -> ArchiveEngine.Result) -> ArchiveEngine.Result {
        var password = input(for: archive)
        while true {
            if ArchiveJob.current?.cancelled == true { return .passwordCancelled }
            let result = $attempt.withValue(password.map { (archive, $0) }, operation: operation)
            if result.ok {
                if let password {
                    session.lock.withLock {
                        if session.archive == archive { session.value = password }
                    }
                }
                return result
            }
            guard let prompt, ArchiveJob.current?.cancelled != true,
                  result.output.contains("Enter password:"),
                  result.output.contains("Break signaled") ||
                    result.output.localizedCaseInsensitiveContains("wrong password") else { return result }
            guard let next = prompt(archive, password != nil) else { return .passwordCancelled }
            guard next.utf8.count <= 4096, !next.contains("\n"), !next.contains("\r"), !next.contains("\0") else {
                return .init(output: "密码不能包含换行、空字符或超过 4096 字节。", status: 2)
            }
            password = next
        }
    }

    static func interactive<T>(_ body: () throws -> T) rethrows -> T {
        try $prompt.withValue(prompt ?? ask, operation: body)
    }

    static func ask(_ archive: URL, retry: Bool) -> String? {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { panel(archive, retry: retry) }
        }
        return DispatchQueue.main.sync { panel(archive, retry: retry) }
    }

    @MainActor private static func panel(_ archive: URL, retry: Bool) -> String? {
        AppDelegate.model?.askingForPassword = true
        defer { AppDelegate.model?.askingForPassword = false }
        let alert = NSAlert()
        alert.messageText = retry ? "密码不正确，请重试" : "请输入压缩包密码"
        alert.informativeText = "「\(archive.lastPathComponent)」\n密码不会写入磁盘。取消将跳过当前压缩包。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "密码"
        field.setAccessibilityLabel("压缩包密码")
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        defer { field.stringValue = "" }
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
}

extension ArchiveEngine.Result {
    static var passwordCancelled: Self { .init(output: "已取消输入密码", status: -55) }
    var cancelledPassword: Bool { status == -55 }
}
