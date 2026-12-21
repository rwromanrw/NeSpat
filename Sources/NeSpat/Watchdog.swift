import Darwin
import Foundation
import IOKit
import IOKit.ps

// MARK: - Установка LaunchAgent сторожа (без пароля, в доме пользователя)

enum WatchdogAgent {
    static let label = "local.nespat.watchdog"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isInstalled: Bool {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String],
              arguments.count == 2, arguments[1] == "--watchdog",
              let executable = arguments.first,
              FileManager.default.isExecutableFile(atPath: executable) else { return false }
        let job = Proc.run("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"])
        return job.ok && job.out.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == "program = \(executable)"
        }
    }

    @discardableResult
    static func install() -> Bool {
        guard let bin = Bundle.main.executableURL?.path, FileManager.default.isExecutableFile(atPath: bin) else {
            return false
        }
        let dir = plistURL.deletingLastPathComponent()
        Paths.ensureDir(dir)
        let domain = "gui/\(getuid())"
        _ = Proc.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(xmlEscape(bin))</string>
                <string>--watchdog</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>StartInterval</key>
            <integer>30</integer>
            <key>ProcessType</key>
            <string>Background</string>
            <key>Nice</key>
            <integer>10</integer>
        </dict>
        </plist>
        """
        guard let data = plist.data(using: .utf8) else { return false }
        do {
            try data.write(to: plistURL, options: .atomic)
        } catch {
            return false
        }
        let boot = Proc.run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
        return boot.ok && isInstalled
    }

    @discardableResult
    static func remove() -> Bool {
        let domain = "gui/\(getuid())"
        _ = Proc.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
        let registered = Proc.run("/bin/launchctl", ["print", "\(domain)/\(label)"]).ok
        guard !registered else { return false }
        do {
            if FileManager.default.fileExists(atPath: plistURL.path) {
                try FileManager.default.removeItem(at: plistURL)
            }
            return true
        } catch {
            return false
        }
    }

    private static func xmlEscape(_ s: String) -> String {
        s
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - Сторож: --watchdog (LaunchAgent будит каждые 30 с, один проход и выход)

enum Watchdog {
    static func run() -> Never {
        tick()
        exit(0)
    }

    private static func tick() {
        let session = SessionStore.load()
        guard session.owned else { return }

        // Таймер истёк — возвращаем сон (страховка даже при живом приложении).
        if let until = session.until, until <= Date() {
            restore(nil, expected: session, requireExpiredDeadline: true) // ожидаемый конец срока — без фразы в панели
            return
        }

        // Приложение мертво — возвращаем сон.
        if !ownerAlive(session) {
            restore("В \(Fmt.clock(Date())) · приложение не запущено", expected: session)
            return
        }

        // Живое приложение само следит за батареей и теплом; здесь страховка от зависшего процесса.
        if batteryCritical() {
            let pct = BatteryReading.read().percent.map { "\($0)%" } ?? "?"
            restore("В \(Fmt.clock(Date())) · заряд \(pct)", expected: session)
        } else if thermalSerious() {
            restore("В \(Fmt.clock(Date())) · перегрев", expected: session)
        }
    }

    private static func ownerAlive(_ s: Session) -> Bool {
        guard s.pid > 0, kill(s.pid, 0) == 0 else { return false }
        // Убеждаемся, что pid принадлежит NeSpat, а не переиспользован системой.
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let len = proc_pidpath(s.pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return false }
        let path = String(decoding: buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return path.contains("NeSpat")
    }

    private static func batteryCritical() -> Bool {
        let bat = BatteryReading.read()
        guard bat.power == .battery, let percent = bat.percent else { return false }
        return percent < AppModel.batteryOffPercent
    }

    private static func thermalSerious() -> Bool {
        ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// - Parameter requireExpiredDeadline: для конца таймера еще раз читаем срок;
    ///   если успели нажать «Еще +1 ч», возврат не делаем.
    private static func restore(_ reason: String?, expected: Session, requireExpiredDeadline: Bool = false) {
        guard let fresh = SessionStore.loadChecked(missingAsEmpty: false),
              fresh.owned, fresh.pid == expected.pid else { return }
        if requireExpiredDeadline, !(fresh.until.map { $0 <= Date() } ?? false) {
            Log.watchdog("skip restore: deadline extended or cleared")
            return
        }

        // Сначала без диалога (sudo -n / кэш). Если не вышло — один системный запрос пароля:
        // без sudoers иначе после падения приложения сон так и останется выключенным.
        var outcome = SleepControl.setSleepDisabled(false, allowPrompt: false)
        if outcome != .confirmed {
            outcome = SleepControl.setSleepDisabled(false, allowPrompt: true)
        }

        let sleepAlreadyOn = PowerInfo.sleepState() == .enabled
        if outcome == .confirmed || sleepAlreadyOn {
            guard var s = SessionStore.loadChecked(missingAsEmpty: false),
                  s.owned, s.pid == expected.pid else {
                // Не стираем запись другого экземпляра. Глобальный флаг мог уже измениться.
                return
            }
            // Пока ждали пароль, срок могли продлить — сессию не затираем,
            // и снова выключаем сон (только что успели его вернуть).
            if requireExpiredDeadline {
                if let until = s.until, until > Date() {
                    let again = SleepControl.setSleepDisabled(true, allowPrompt: false)
                    if again == .confirmed || PowerInfo.sleepState() == .disabled {
                        Log.watchdog("skip session clear: deadline extended, sleep disabled again")
                    } else {
                        // Продление на диске есть, но снова выключить сон не вышло — покажем в панели.
                        s.lastReason = "В \(Fmt.clock(Date())) · «Еще +1 ч» есть, но снова выключить сон не удалось"
                        SessionStore.save(s)
                        Log.watchdog("deadline extended but failed to disable sleep again")
                    }
                    return
                }
            }
            s.owned = false
            s.until = nil
            s.durationID = nil
            s.lastLidAwakeSeconds = nil
            s.lidClosedAt = nil
            s.lidHeartbeatAt = nil
            s.lastReason = reason
            SessionStore.save(s)
            Log.watchdog("sleep restored: \(reason ?? "timer")")
        } else if outcome == .canceled {
            Log.watchdog("restore canceled by user (\(reason ?? "?"))")
        } else {
            Log.watchdog("failed to restore sleep (\(reason ?? "?")): \(outcome)")
        }
    }
}
