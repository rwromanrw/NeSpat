import Foundation

// MARK: - Узкое правило sudoers (по желанию)

/// Одна строка в `/etc/sudoers.d/ne-spat`: только `pmset -a disablesleep 0|1` без пароля.
enum SudoersRights {
    static let filePath = "/etc/sudoers.d/ne-spat"

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: filePath)
    }

    /// Установить правило. macOS один раз спросит пароль администратора.
    @discardableResult
    static func install() -> Bool {
        let user = NSUserName()
        guard !user.isEmpty, user != "root" else { return false }
        // Без wildcard: ровно две команды.
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
        Paths.ensureDir(Paths.supportDir)
        let tmp = Paths.supportDir.appendingPathComponent("ne-spat.sudoers.tmp")
        guard let data = rule.data(using: .utf8),
              (try? data.write(to: tmp, options: .atomic)) != nil else { return false }

        let src = shellSingleQuoted(tmp.path)
        let shell = [
            "/usr/sbin/visudo -cf \(src)",
            "/bin/cp \(src) /etc/sudoers.d/ne-spat",
            "/usr/sbin/chown root:wheel /etc/sudoers.d/ne-spat",
            "/bin/chmod 0440 /etc/sudoers.d/ne-spat",
            "/bin/rm -f \(src)"
        ].joined(separator: " && ")

        let r = Proc.run("/usr/bin/osascript", [
            "-e", "do shell script \(appleScriptQuoted(shell)) with administrator privileges"
        ])
        return r.ok && isInstalled
    }

    /// Убрать правило. Снова один диалог пароля.
    @discardableResult
    static func remove() -> Bool {
        let r = Proc.run("/usr/bin/osascript", [
            "-e", "do shell script \"/bin/rm -f /etc/sudoers.d/ne-spat\" with administrator privileges"
        ])
        return r.ok && !isInstalled
    }

    private static func shellSingleQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptQuoted(_ s: String) -> String {
        "\"" + s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        + "\""
    }
}
