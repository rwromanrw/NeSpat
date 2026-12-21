import Foundation
import Darwin

// MARK: - Состояние сессии (один файл)

struct Session: Equatable {
    /// Сессию включило это приложение (флаг наш, а не чужой).
    var owned: Bool = false
    /// До какого момента держать (nil — без ограничения / наследие ∞).
    var until: Date?
    /// Выбранный срок («1 ч», «24 ч»), чтобы не угадывать по остатку.
    var durationID: String?
    /// Причина последнего автоотключения или сбоя возврата сна.
    var lastReason: String?
    /// PID приложения, включившего сессию.
    var pid: Int32 = 0

    /// Когда крышку закрыли при нашей сессии (идёт замер «под крышкой»).
    var lidClosedAt: Date?
    /// Последний тик «ещё не спал» при закрытой крышке.
    var lidHeartbeatAt: Date?
    /// Итог последнего замера: сколько секунд реально не спал под крышкой.
    var lastLidAwakeSeconds: TimeInterval?
    /// Уже показали уведомление «осталось меньше 5 минут» для текущего дедлайна.
    var timerWarnSent: Bool = false
    /// Уже предупредили о заряде ниже 20% в текущем эпизоде разряда.
    var batteryWarnSent: Bool = false
}

extension Session: Codable {
    enum CodingKeys: String, CodingKey {
        case owned, until, durationID, lastReason, pid
        case lidClosedAt, lidHeartbeatAt, lastLidAwakeSeconds
        case timerWarnSent, batteryWarnSent
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Старые session.json без новых полей не должны сбрасывать всю сессию.
        owned = try c.decode(Bool.self, forKey: .owned)
        until = try c.decodeIfPresent(Date.self, forKey: .until)
        durationID = try c.decodeIfPresent(String.self, forKey: .durationID)
        lastReason = try c.decodeIfPresent(String.self, forKey: .lastReason)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid) ?? 0
        lidClosedAt = try c.decodeIfPresent(Date.self, forKey: .lidClosedAt)
        lidHeartbeatAt = try c.decodeIfPresent(Date.self, forKey: .lidHeartbeatAt)
        lastLidAwakeSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .lastLidAwakeSeconds)
        timerWarnSent = try c.decodeIfPresent(Bool.self, forKey: .timerWarnSent) ?? false
        batteryWarnSent = try c.decodeIfPresent(Bool.self, forKey: .batteryWarnSent) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(owned, forKey: .owned)
        try c.encodeIfPresent(until, forKey: .until)
        try c.encodeIfPresent(durationID, forKey: .durationID)
        try c.encodeIfPresent(lastReason, forKey: .lastReason)
        try c.encode(pid, forKey: .pid)
        try c.encodeIfPresent(lidClosedAt, forKey: .lidClosedAt)
        try c.encodeIfPresent(lidHeartbeatAt, forKey: .lidHeartbeatAt)
        try c.encodeIfPresent(lastLidAwakeSeconds, forKey: .lastLidAwakeSeconds)
        try c.encode(timerWarnSent, forKey: .timerWarnSent)
        try c.encode(batteryWarnSent, forKey: .batteryWarnSent)
    }
}

enum SessionStore {
    static func load() -> Session { loadChecked() ?? Session() }

    /// nil means unreadable/corrupt, not an empty or finished session.
    static func loadChecked(missingAsEmpty: Bool = true) -> Session? {
        var s: Session
        do {
            s = try JSONDecoder().decode(Session.self, from: Data(contentsOf: Paths.sessionFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return missingAsEmpty ? Session() : nil
        } catch {
            return nil
        }
        // Убрать устаревшие фразы про конец таймера из прошлых версий.
        if let reason = s.lastReason,
           reason.contains("таймер") || reason.hasPrefix("Сон возвращён: таймер") {
            s.lastReason = nil
        }
        return s
    }

    @discardableResult
    static func save(_ s: Session) -> Bool {
        do {
            try FileManager.default.createDirectory(at: Paths.supportDir, withIntermediateDirectories: true)
            try JSONEncoder().encode(s).write(to: Paths.sessionFile, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Приложение-владелец сессии живо и это именно NeSpat (не чужой PID после переиспользования).
    static func ownerAlive(_ s: Session) -> Bool {
        guard s.owned, s.pid > 0 else { return false }
        guard kill(s.pid, 0) == 0 else { return false }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let len = proc_pidpath(s.pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return false }
        let path = String(decoding: buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return path.contains("NeSpat")
    }
}
