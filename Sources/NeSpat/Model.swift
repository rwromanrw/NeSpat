import AppKit
import Foundation
import SwiftUI

// MARK: - Модель приложения (главный поток, тик 5 с)

/// Весь доступ — из главного потока (Timer в главном RunLoop), поэтому @unchecked Sendable безопасно.
final class AppModel: ObservableObject, @unchecked Sendable {

    enum Status: Equatable {
        case on            // наша сессия, подтверждено
        case off           // обычный сон
        case foreign       // сон выключен не этим приложением
        case unknown       // не удалось подтвердить
    }

    enum Duration: String, CaseIterable, Identifiable {
        case h1 = "1 ч"
        case h3 = "3 ч"
        case h8 = "8 ч"
        case h24 = "24 ч"
        case test = "2 мин (тест)"
        var id: String { rawValue }
        var seconds: TimeInterval? {
            switch self {
            case .h1: 3600
            case .h3: 10800
            case .h8: 28800
            case .h24: 86_400
            case .test: 120
            }
        }
    }

    /// Пороги заряда: общие для панели и сторожа.
    static let batteryWarnPercent = 20
    static let batteryOffPercent = 10

    /// Если между тиками больше этого — считаем, что Mac успел поспать (тики не шли).
    private static let sleepGap: TimeInterval = 90

    // UI-состояние
    @Published var menuMetrics = "…"
    @Published var status: Status = .unknown
    @Published var sample = StatsSampler.Sample()
    @Published var duration: Duration = .h1
    @Published var remaining: TimeInterval?
    @Published var deadlineAt: Date?
    @Published var lastReason: String?
    @Published var lastLidAwakeSeconds: TimeInterval?
    /// Сейчас идет замер под закрытой крышкой (живой счетчик).
    @Published var lidAwakeLive = false
    @Published var busy = false
    @Published var launchAtLogin = false
    @Published var sudoersInstalled = false
    @Published var watchdogInstalled = false
    @Published var timerWarnEnabled = Prefs.timerWarnEnabled
    @Published var keepExternalDisplayAwake = Prefs.keepExternalDisplayAwake
    /// После удачного включения/продления в этом открытии панели: «До …», иначе «Осталось …».
    @Published var showAbsoluteDeadline = false

    let testTimerAvailable: Bool

    private let sampler = StatsSampler()
    private var timer: Timer?
    private var session = Session()
    private var lastLid: Bool?
    private var durationBeforeToggle: Duration?
    private var operationNotice: String?
    private var sleepTransitionPending = false
    /// Пауза после неудачного автовозврата сна (без нового диалога пароля).
    private var autoRestoreCooldownUntil: Date?
    /// После диалога 10–19% не слать сразу то же уведомление.
    private var suppressBatteryNoticeOnce = false

    init(testTimer: Bool) {
        testTimerAvailable = testTimer
        session = SessionStore.load()
        adoptSessionOnLaunch()
        launchAtLogin = LoginItem.isEnabled
        sudoersInstalled = SudoersRights.isInstalled
        refreshWatchdogStatus()
        timerWarnEnabled = Prefs.timerWarnEnabled
        keepExternalDisplayAwake = Prefs.keepExternalDisplayAwake
        // Без нашей сессии замер крышки в UI не показываем. На диск пишем только если
        // никто не владеет файлом: иначе вторая копия затрет живую сессию.
        if session.owned {
            lastLidAwakeSeconds = session.lastLidAwakeSeconds
        } else {
            lastLidAwakeSeconds = nil
            let disk = SessionStore.load()
            if !disk.owned, disk.lastLidAwakeSeconds != nil {
                var s = disk
                s.lastLidAwakeSeconds = nil
                s.lidClosedAt = nil
                s.lidHeartbeatAt = nil
                SessionStore.save(s)
                session.lastLidAwakeSeconds = nil
            }
        }
        lastReason = session.lastReason
        migrateLegacyUnlimitedIfNeeded()
        loadDurationFromSession()
        if timerWarnEnabled {
            Notices.requestAuthorizationIfNeeded()
        }
        LidWindowKeeper.shared.start()
        if keepExternalDisplayAwake {
            LidWindowKeeper.shared.requestAccessIfNeeded()
        }
        tick()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    var durations: [Duration] {
        testTimerAvailable ? Duration.allCases : Duration.allCases.filter { $0 != .test }
    }

    /// Выбор срока: если режим выключен — включает «Не спать»; если включен — только двигает дедлайн.
    func setDuration(_ d: Duration) {
        if status == .on, session.owned {
            if applyDeadline(Date().addingTimeInterval(d.seconds ?? 0), absoluteHint: true, durationID: d.rawValue) {
                duration = d
            }
            return
        }
        // Включать можно только после чтения подтвержденного обычного сна.
        if !canStartFromNormalSleep() { return }
        if !confirmLowBatteryIfNeeded() { return }
        // После диалога флаг мог сменить кто-то другой — перечитываем.
        if !canStartFromNormalSleep() { return }
        warnIfNoAutoRestoreRights()
        // После последнего окна еще раз: кабель могли вынуть, флаг мог сменить.
        if !canStartFromNormalSleep() { return }
        if !confirmCriticalBatteryStillOk() { return }
        durationBeforeToggle = duration
        duration = d
        toggle(true)
    }

    /// Без правила sudoers автовозврат сна по таймеру/батарее может не сработать.
    private func warnIfNoAutoRestoreRights() {
        sudoersInstalled = SudoersRights.isInstalled
        guard !sudoersInstalled else { return }
        let alert = NSAlert()
        alert.messageText = "Права не настроены"
        alert.informativeText = "Режим можно включить и с паролем. Но по таймеру или при низком заряде обычный сон сам может не вернуться. Надежнее: Настройки → Настроить права (и по желанию включить сторожа)."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Понятно")
        _ = alert.runModal()
    }

    private func canStartFromNormalSleep() -> Bool {
        let state = PowerInfo.sleepState()
        if state == .enabled { return true }
        tick()
        return false
    }

    /// Панель закрыли: следующий показ срока — «Осталось», не «До».
    func notePanelClosed() {
        showAbsoluteDeadline = false
    }

    /// Режим наш и включен — можно показать «Выключить».
    var canTurnOff: Bool {
        status == .on && session.owned
    }

    /// Можно показать «Еще +1 ч»: наша сессия с таймером (не «без лимита»).
    var canExtendOneHour: Bool {
        canTurnOff && session.until != nil
    }

    /// Продлить дедлайн на час без смены системного флага сна (пароль не нужен).
    func extendOneHour() {
        guard session.owned, let until = session.until else { return }
        let base = max(until, Date())
        _ = applyDeadline(base.addingTimeInterval(3600), absoluteHint: true)
    }

    func installSudoers() {
        guard !busy else { return }
        guard !session.owned else {
            operationNotice = "Сначала выключите режим, чтобы изменить настройки защиты"
            lastReason = operationNotice
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = SudoersRights.install()
            DispatchQueue.main.async {
                guard let self else { return }
                self.sudoersInstalled = SudoersRights.isInstalled
                self.busy = false
                if !ok, !self.sudoersInstalled {
                    self.lastReason = "Права не установлены (отмена или ошибка)"
                }
            }
        }
    }

    func removeSudoers() {
        guard !busy else { return }
        guard !session.owned else {
            operationNotice = "Сначала выключите режим, чтобы изменить настройки защиты"
            lastReason = operationNotice
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = SudoersRights.remove()
            DispatchQueue.main.async {
                guard let self else { return }
                self.sudoersInstalled = SudoersRights.isInstalled
                self.busy = false
            }
        }
    }

    func setTimerWarnEnabled(_ on: Bool) {
        timerWarnEnabled = on
        Prefs.timerWarnEnabled = on
        if on {
            Notices.requestAuthorizationIfNeeded()
        }
    }

    func setKeepExternalDisplayAwake(_ on: Bool) {
        keepExternalDisplayAwake = on
        Prefs.keepExternalDisplayAwake = on
        if on {
            LidWindowKeeper.shared.requestAccessIfNeeded()
        }
    }

    /// Гасить экраны при закрытой крышке, кроме случая: галочка включена и внешний монитор на месте.
    private func blankDisplaysOnLidClose() {
        if keepExternalDisplayAwake, PowerInfo.hasExternalDisplay() { return }
        SleepControl.displaysleepnow()
    }

    private func refreshWatchdogStatus() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let registered = WatchdogAgent.isInstalled
            DispatchQueue.main.async {
                guard let self, !self.busy else { return }
                self.watchdogInstalled = registered
            }
        }
    }

    func setWatchdogEnabled(_ on: Bool) {
        guard !busy else { return }
        guard !session.owned else {
            operationNotice = "Сначала выключите режим, чтобы изменить настройки защиты"
            lastReason = operationNotice
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = on ? WatchdogAgent.install() : WatchdogAgent.remove()
            let registered = WatchdogAgent.isInstalled
            DispatchQueue.main.async {
                guard let self else { return }
                self.watchdogInstalled = registered
                self.busy = false
                self.operationNotice = ok ? nil : (on ? "Не удалось включить сторожа" : "Не удалось выключить сторожа")
                self.lastReason = self.operationNotice ?? self.session.lastReason
            }
        }
    }

    // MARK: Тик

    func tick() {
        // Не перечитываем промежуточную сессию, пока система меняет режим.
        guard !sleepTransitionPending else { return }
        let lid = PowerInfo.lidClosed()
        let lidClosed = lid == true
        // Под крышкой не долбим CPU/память: меню никто не смотрит.
        var fresh = sampler.sample(full: !lidClosed)
        if lidClosed {
            fresh.cpuPercent = sample.cpuPercent
            fresh.memUsedBytes = sample.memUsedBytes
            fresh.memTotalBytes = sample.memTotalBytes
        }
        if sample != fresh { sample = fresh }

        let state = PowerInfo.sleepState()
        refreshSessionFromDisk()

        // Честный статус
        switch state {
        case .disabled:
            status = session.owned ? .on : .foreign
        case .enabled:
            status = .off
            if session.owned { endSession(reason: nil) }
        case .unknown:
            status = .unknown
        }
        lastReason = operationNotice ?? session.lastReason
        lastLidAwakeSeconds = session.lastLidAwakeSeconds

        guard session.owned else {
            remaining = nil
            deadlineAt = nil
            lastLid = lid
            updateMenuMetrics()
            return
        }

        // Таймер
        if let until = session.until {
            deadlineAt = until
            remaining = until.timeIntervalSinceNow
            if until <= Date() {
                // Ожидаемый конец срока — без лишней «причины» в панели.
                autoOff(nil)
                updateMenuMetrics()
                return
            }
            if timerWarnEnabled,
               let left = remaining, left > 0, left <= 300, !session.timerWarnSent {
                session.timerWarnSent = true
                SessionStore.save(session)
                Notices.timerFiveMinutesLeft()
            }
        } else {
            deadlineAt = nil
            remaining = nil
        }

        // Батарея: пороги только «от батареи». От сети и неизвестно — не режем.
        if sample.charging == false, let percent = sample.batteryPercent {
            if percent < Self.batteryOffPercent {
                autoOff("В \(Fmt.clock(Date())) · заряд \(percent)%")
                updateMenuMetrics()
                return
            }
            if percent < Self.batteryWarnPercent {
                maybeWarnLowBattery(percent, lidClosed: lidClosed)
            } else if session.batteryWarnSent {
                session.batteryWarnSent = false
                SessionStore.save(session)
            }
        } else if sample.charging == true, session.batteryWarnSent {
            session.batteryWarnSent = false
            SessionStore.save(session)
        }

        // Тепло — всегда, в том числе под крышкой.
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            autoOff("В \(Fmt.clock(Date())) · перегрев")
            updateMenuMetrics()
            return
        } else if let t = sample.temperatureC, t >= 95 {
            autoOff("В \(Fmt.clock(Date())) · температура \(Int(t))°")
            updateMenuMetrics()
            return
        }

        trackLid(closed: lid, sleepDisabled: state == .disabled)
        updateMenuMetrics()
    }

    private func updateMenuMetrics() {
        let temp = sample.temperatureC.map { String(format: "%2d°", Int($0.rounded())) } ?? " —"
        let cpu = sample.cpuPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? " —"
        let mem: String
        if sample.memTotalBytes > 0 {
            let p = Int((Double(sample.memUsedBytes) / Double(sample.memTotalBytes) * 100).rounded())
            mem = String(format: "%2d%%", p)
        } else {
            mem = " —"
        }
        let title = "\(temp) \(cpu) \(mem)"
        if title != menuMetrics { menuMetrics = title }
    }

    // MARK: Крышка

    private func trackLid(closed: Bool?, sleepDisabled: Bool) {
        guard let closed else {
            lastLid = nil
            return
        }

        if closed {
            if lastLid == false || (lastLid == nil && session.lidClosedAt == nil) {
                // Только что закрыли (или старт с уже закрытой крышкой).
                beginLidAwake()
                if sleepDisabled {
                    blankDisplaysOnLidClose()
                }
            } else if session.lidClosedAt != nil {
                pulseLidHeartbeat()
            }
        } else if lastLid == true || session.lidClosedAt != nil {
            // Открыли крышку — фиксируем итог.
            finalizeLidAwake()
        }

        lastLid = closed
    }

    private func beginLidAwake() {
        // Новый цикл крышки: прошлый итог убираем только здесь, счетчик с нуля.
        let now = Date()
        session.lastLidAwakeSeconds = nil
        lastLidAwakeSeconds = nil
        lidAwakeLive = true
        session.lidClosedAt = now
        session.lidHeartbeatAt = now
        SessionStore.save(session)
    }

    private func pulseLidHeartbeat() {
        let now = Date()
        if let hb = session.lidHeartbeatAt, now.timeIntervalSince(hb) > Self.sleepGap {
            // Тики долго не шли — Mac, скорее всего, спал. Режем замер по последнему «жив».
            finalizeLidAwake()
            return
        }
        session.lidHeartbeatAt = now
        lidAwakeLive = true
        // Живой счетчик, пока крышка закрыта (если панель все же открыта).
        if let start = session.lidClosedAt {
            let seconds = max(0, now.timeIntervalSince(start))
            if seconds >= 5 {
                lastLidAwakeSeconds = seconds
            }
        }
        SessionStore.save(session)
    }

    private func finalizeLidAwake() {
        guard let start = session.lidClosedAt else { return }
        let end = session.lidHeartbeatAt ?? start
        let seconds = max(0, end.timeIntervalSince(start))
        // Короткие ложные срабатывания (< 5 с) не показываем.
        if seconds >= 5 {
            session.lastLidAwakeSeconds = seconds
            lastLidAwakeSeconds = seconds
        } else if !lidAwakeLive {
            // не трогаем уже сохраненный «прошлый раз»
        } else {
            // Был короткий ложный цикл — прошлый итог уже сбросили в begin; оставляем пусто.
            session.lastLidAwakeSeconds = nil
            lastLidAwakeSeconds = nil
        }
        session.lidClosedAt = nil
        session.lidHeartbeatAt = nil
        lidAwakeLive = false
        SessionStore.save(session)
    }

    // MARK: Действия пользователя

    func toggle(_ on: Bool) {
        runSleepChange(disable: on, followUp: on ? .toggleOn : .toggleOff)
    }

    /// Явно вернуть обычный сон (в том числе чужой флаг).
    func forceRestoreSleep() {
        runSleepChange(disable: false, followUp: .restore)
    }

    private enum SleepFollowUp: Sendable {
        case toggleOn
        case toggleOff
        case restore
        case quit
        case autoOff(String?)
    }

    /// pmset и диалог пароля не в потоке окна: иначе панель замирает на время ожидания.
    private func runSleepChange(disable: Bool, followUp: SleepFollowUp, allowPrompt: Bool = true) {
        guard !busy else { return }
        if case .toggleOn = followUp {
            // До системной команды нужен сохраненный срок. Сторож сможет вернуть сон
            // даже если приложение завершится до ответа системной команды.
            guard canStartFromNormalSleep(), let disk = SessionStore.loadChecked(),
                  !disk.owned || disk.pid == getpid() || !SessionStore.ownerAlive(disk) else {
                if let previous = durationBeforeToggle { duration = previous }
                durationBeforeToggle = nil
                suppressBatteryNoticeOnce = false
                operationNotice = "Не удалось безопасно начать сеанс"
                lastReason = operationNotice
                return
            }
            var prepared = Session()
            prepared.owned = true
            prepared.pid = getpid()
            prepared.durationID = duration.rawValue
            prepared.until = Date().addingTimeInterval(duration.seconds ?? 86_400)
            guard SessionStore.save(prepared) else {
                if let previous = durationBeforeToggle { duration = previous }
                durationBeforeToggle = nil
                suppressBatteryNoticeOnce = false
                operationNotice = "Не удалось сохранить таймер. Режим не включен"
                lastReason = operationNotice
                return
            }
            session = prepared
        }
        operationNotice = nil
        busy = true
        sleepTransitionPending = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = SleepControl.setSleepDisabled(disable, allowPrompt: allowPrompt)
            if disable, outcome == .confirmed, PowerInfo.lidClosed() == true {
                DispatchQueue.main.async { [weak self] in
                    self?.blankDisplaysOnLidClose()
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.applySleep(outcome, followUp: followUp)
                self.sleepTransitionPending = false
                self.busy = false
                self.tick()
            }
        }
    }

    private func applySleep(_ outcome: SleepControl.Outcome, followUp: SleepFollowUp) {
        switch followUp {
        case .toggleOn:
            switch outcome {
            case .confirmed:
                session.owned = true
                session.pid = getpid()
                session.lastReason = nil
                session.timerWarnSent = false
                session.batteryWarnSent = false
                session.durationID = duration.rawValue
                let sec = duration.seconds ?? 86_400
                _ = applyDeadline(Date().addingTimeInterval(sec), absoluteHint: true)
                durationBeforeToggle = nil
                autoRestoreCooldownUntil = nil
                if PowerInfo.lidClosed() == true {
                    beginLidAwake()
                    lastLid = true
                }
            case .notConfirmed, .canceled:
                suppressBatteryNoticeOnce = false
                if outcome == .canceled || PowerInfo.sleepState() == .enabled {
                    endSession(reason: nil)
                    if let previous = durationBeforeToggle { duration = previous }
                }
                if outcome == .notConfirmed {
                    operationNotice = "Не удалось подтвердить включение режима"
                }
                durationBeforeToggle = nil
                showAbsoluteDeadline = false
            }
        case .toggleOff:
            if outcome == .confirmed {
                endSession(reason: nil)
            } else {
                rememberSleepFailure("Не удалось вернуть обычный сон")
            }
        case .restore:
            if outcome == .confirmed {
                endSession(reason: nil)
            } else if outcome == .canceled {
                // Отмена: сессию не трогаем.
            } else {
                rememberSleepFailure("Не удалось вернуть обычный сон")
            }
        case .quit:
            if outcome == .confirmed {
                endSession(reason: nil)
                NSApp.terminate(nil)
            } else {
                rememberSleepFailure("Не удалось вернуть обычный сон перед выходом")
            }
        case .autoOff(let reason):
            if outcome == .confirmed {
                autoRestoreCooldownUntil = nil
                endSession(reason: reason)
            } else {
                autoRestoreCooldownUntil = Date().addingTimeInterval(180)
                rememberSleepFailure("Не удалось вернуть обычный сон. Повтор без запроса пароля через 3 мин.")
            }
        }
    }

    private func rememberSleepFailure(_ message: String) {
        lastReason = message
        // Наблюдатель / не наша сессия: ошибку только на экране, чужой session.json не трогаем.
        guard session.owned else { return }
        let disk = SessionStore.load()
        if disk.owned, disk.pid != getpid(), SessionStore.ownerAlive(disk) {
            return
        }
        session.lastReason = message
        SessionStore.save(session)
    }

    @discardableResult
    private func applyDeadline(_ until: Date, absoluteHint: Bool, durationID: String? = nil) -> Bool {
        var updated = session
        updated.until = until
        updated.timerWarnSent = false
        updated.durationID = durationID ?? updated.durationID ?? duration.rawValue
        guard SessionStore.save(updated) else {
            operationNotice = "Не удалось сохранить новый срок. Действует прежний таймер"
            lastReason = operationNotice
            return false
        }
        session = updated
        operationNotice = nil
        deadlineAt = until
        remaining = until.timeIntervalSinceNow
        if absoluteHint { showAbsoluteDeadline = true }
        return true
    }

    private func confirmLowBatteryIfNeeded() -> Bool {
        let bat = BatteryReading.read()
        // От сети — без ограничений. Неизвестно — не блокируем зря.
        guard bat.power == .battery, let percent = bat.percent else { return true }
        if percent < Self.batteryOffPercent {
            return showBatteryTooLow(percent: percent)
        }
        if percent < Self.batteryWarnPercent {
            let alert = NSAlert()
            alert.messageText = "Мало заряда"
            alert.informativeText = "Сейчас \(percent)%, питание от батареи. Лучше сначала поставить на зарядку. Включить все равно?"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Все равно включить")
            alert.addButton(withTitle: "Отмена")
            let ok = alert.runModal() == .alertFirstButtonReturn
            if ok { suppressBatteryNoticeOnce = true }
            return ok
        }
        return true
    }

    /// Повторная проверка после диалогов: ниже 10% от батареи — не включаем.
    private func confirmCriticalBatteryStillOk() -> Bool {
        let bat = BatteryReading.read()
        guard bat.power == .battery, let percent = bat.percent else { return true }
        guard percent < Self.batteryOffPercent else { return true }
        return showBatteryTooLow(percent: percent)
    }

    private func showBatteryTooLow(percent: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Слишком низкий заряд"
        alert.informativeText = "Сейчас \(percent)%, питание от батареи. Ниже 10% режим включать нельзя — ноутбук может сесть."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Понятно")
        _ = alert.runModal()
        return false
    }

    /// Один раз за эпизод; без уведомления, если крышка закрыта; не дублируем стартовый диалог.
    private func maybeWarnLowBattery(_ percent: Int, lidClosed: Bool) {
        if suppressBatteryNoticeOnce {
            suppressBatteryNoticeOnce = false
            session.batteryWarnSent = true
            SessionStore.save(session)
            return
        }
        guard !session.batteryWarnSent else { return }
        guard !lidClosed else { return }
        session.batteryWarnSent = true
        SessionStore.save(session)
        Notices.lowBattery(percent: percent)
    }

    /// Старые сессии с ∞ (until == nil) переводим на 24 ч один раз.
    private func migrateLegacyUnlimitedIfNeeded() {
        guard session.owned, session.until == nil else { return }
        session.until = Date().addingTimeInterval(86_400)
        session.durationID = Duration.h24.rawValue
        session.timerWarnSent = false
        SessionStore.save(session)
        duration = .h24
    }

    private func loadDurationFromSession() {
        if let id = session.durationID, let d = Duration(rawValue: id) {
            duration = d
        }
        if let until = session.until {
            deadlineAt = until
            remaining = until.timeIntervalSinceNow
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        if LoginItem.setEnabled(on) {
            launchAtLogin = on
        } else {
            launchAtLogin = LoginItem.isEnabled
        }
    }

    /// Открыть системный «Мониторинг системы» (Activity Monitor).
    func openActivityMonitor() {
        let candidates = [
            "/System/Applications/Utilities/Activity Monitor.app",
            "/Applications/Utilities/Activity Monitor.app"
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
            return
        }
    }

    func quit() {
        guard session.owned else {
            NSApp.terminate(nil)
            return
        }
        runSleepChange(disable: false, followUp: .quit)
    }

    // MARK: Внутреннее

    private func adoptSessionOnLaunch() {
        guard session.owned else { return }
        if session.pid != getpid(), SessionStore.ownerAlive(session) {
            // Живой другой экземпляр владеет сессией: диск не трогаем, мы не владелец.
            session.owned = false
            session.until = nil
            return
        }
        // Перезапуск того же приложения: сессия остаётся нашей.
        session.pid = getpid()
        SessionStore.save(session)
    }

    private func refreshSessionFromDisk() {
        guard let disk = SessionStore.loadChecked(missingAsEmpty: !session.owned) else { return }
        if disk.owned, disk.pid != getpid(), SessionStore.ownerAlive(disk) {
            // Сессией владеет другой живой экземпляр: мы наблюдатель, диск не переписываем.
            session.owned = false
            session.until = nil
            session.lastReason = disk.lastReason
            session.lastLidAwakeSeconds = disk.lastLidAwakeSeconds
            return
        }
        session = disk
    }

    private func autoOff(_ reason: String?) {
        if let until = autoRestoreCooldownUntil, Date() < until {
            return
        }
        // Автоматика без нового диалога пароля (кэш/sudoers или тихий отказ + пауза).
        runSleepChange(disable: false, followUp: .autoOff(reason), allowPrompt: false)
    }

    private func endSession(reason: String?) {
        // Замер под крышкой как был; итог на диске после выключения режима не храним:
        // при следующем открытии через день эта цифра уже не нужна.
        finalizeLidAwake()
        session.owned = false
        session.until = nil
        session.durationID = nil
        session.lastLidAwakeSeconds = nil
        session.lidClosedAt = nil
        session.lidHeartbeatAt = nil
        session.timerWarnSent = false
        session.batteryWarnSent = false
        session.lastReason = reason
        SessionStore.save(session)
        remaining = nil
        deadlineAt = nil
        showAbsoluteDeadline = false
        autoRestoreCooldownUntil = nil
        lastReason = session.lastReason
        lastLidAwakeSeconds = nil
        lidAwakeLive = false
    }
}
