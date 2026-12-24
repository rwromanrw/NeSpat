import AppKit
import MenuBarExtraAccess
import SwiftUI

// MARK: - Приложение в строке меню

struct NeSpatApp: App {
    @StateObject private var model: AppModel
    @State private var isMenuPresented = false

    init() {
        let testTimer = CommandLine.arguments.contains("--test-timer")
        _model = StateObject(wrappedValue: AppModel(testTimer: testTimer))
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model, panelOpen: isMenuPresented)
        } label: {
            // MenuBarExtra снимает SwiftUI-цвет с SF Symbol → цветная NSImage (не template).
            HStack(spacing: 4) {
                Image(nsImage: MenuBarCup.image(for: model.status))
                Text(model.menuMetrics)
                    .font(.system(size: 14, weight: .regular))
                    .monospacedDigit()
            }
            .frame(minWidth: 100, alignment: .leading)
        }
        // menuBarExtraAccess обязан идти сразу после MenuBarExtra.
        .menuBarExtraAccess(isPresented: $isMenuPresented) { item in
            // v2: сброс залипшей позиции под вырезом. Preferred Position — только если ещё нет
            // (иначе каждый запуск затирает ⌘-перетаскивание пользователя).
            let name = "local.nespat.statusItem.v2"
            let defaults = UserDefaults.standard
            let visibleKey = "NSStatusItem Visible \(name)"
            let visibleCCKey = "NSStatusItem VisibleCC \(name)"
            let positionKey = "NSStatusItem Preferred Position \(name)"
            if !defaults.bool(forKey: visibleKey) { defaults.set(true, forKey: visibleKey) }
            if !defaults.bool(forKey: visibleCCKey) { defaults.set(true, forKey: visibleCCKey) }
            if defaults.object(forKey: positionKey) == nil {
                defaults.set(220, forKey: positionKey)
            }
            let autosaveName = NSStatusItem.AutosaveName(name)
            if item.autosaveName != autosaveName { item.autosaveName = autosaveName }
            if !item.isVisible { item.isVisible = true }
        }
        .menuBarExtraStyle(.window)
        .onChange(of: isMenuPresented) { _, open in
            if !open { model.notePanelClosed() }
        }
    }
}

// MARK: - Цветная чашка для строки меню

/// MenuBarExtra рисует обычные SF Symbol как шаблон (без цвета).
/// Для статусов с цветом — готовая NSImage с isTemplate=false.
enum MenuBarCup {
    /// Кэш: иначе SwiftUI пересобирает картинку на каждый тик метрик.
    private static let offImage: NSImage = make(color: nil)
    private static let onImage: NSImage = make(color: .systemGreen)
    private static let foreignImage: NSImage = make(color: .systemYellow)
    private static let unknownImage: NSImage = make(color: .systemRed)

    static func image(for status: AppModel.Status) -> NSImage {
        switch status {
        case .off: offImage
        case .on: onImage
        case .foreign: foreignImage
        case .unknown: unknownImage
        }
    }

    private static func make(color: NSColor?) -> NSImage {
        let symbol = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "Не спать")
            ?? NSImage(size: NSSize(width: 14, height: 14))
        let sized = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        guard let color else {
            let img = symbol.withSymbolConfiguration(sized) ?? symbol
            img.isTemplate = true
            return img
        }
        let config = sized.applying(.init(paletteColors: [color]))
        if let configured = symbol.withSymbolConfiguration(config) {
            let img = configured.copy() as? NSImage ?? configured
            img.isTemplate = false
            return img
        }
        let img = symbol.copy() as? NSImage ?? symbol
        img.isTemplate = false
        let size = img.size
        guard size.width > 0, size.height > 0 else { return img }
        img.lockFocus()
        color.set()
        NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
        img.unlockFocus()
        return img
    }
}

// MARK: - Панель (стиль системных меню macOS)

struct PanelView: View {
    @ObservedObject var model: AppModel
    var panelOpen: Bool
    @State private var showSettings = false
    @State private var openHelp: SettingsHelp?

    /// Системная иерархия: название чуть заметнее, остальное regular.
    private let titleFont = Font.body.weight(.medium)
    private let bodyFont = Font.body
    private let captionFont = Font.caption
    private let hPad: CGFloat = 16
    private let chipHeight: CGFloat = 28

    private enum SettingsHelp: String, Identifiable {
        case timerWarn, watchdog, rights, externalDisplay
        var id: String { rawValue }

        var text: String {
            switch self {
            case .timerWarn:
                return "За 5 минут до конца таймера macOS покажет уведомление. Продлить можно кнопкой «Еще +1 ч»."
            case .watchdog:
                return "Страховка: если приложение упало, а режим еще включен, сторож вернет обычный сон. Это не автозапуск приложения. В объектах входа macOS может появиться вторая строка NeSpat."
            case .rights:
                return "Один раз пароль администратора. Дальше включение и выключение режима без диалога. Правило только для команды pmset disablesleep."
            case .externalDisplay:
                return "Если галочка включена и подключен внешний монитор, при закрытии крышки картинка на нем остается. Окна с экрана ноутбука сворачиваются и не переезжают на HDMI. Для этого macOS один раз попросит Универсальный доступ. Если монитора нет, экраны гаснут как раньше. По умолчанию выключено."
            }
        }
    }

    var body: some View {
        Group {
            if showSettings {
                settingsScreen
            } else {
                mainScreen
            }
        }
        .padding(.vertical, 12)
        .frame(width: 320)
        .font(bodyFont)
        .onChange(of: panelOpen) { _, open in
            // Окно MenuBarExtra не уничтожается при закрытии, поэтому экран настроек иначе остается.
            if !open {
                showSettings = false
                openHelp = nil
            }
        }
    }

    private var mainScreen: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            thinDivider
            durationBlock
            thinDivider
            metrics
            thinDivider
            monitoringRow
            thinDivider
            mainFooter
        }
    }

    private var settingsScreen: some View {
        VStack(alignment: .leading, spacing: 0) {
            settingsHeader
            thinDivider
            settingsBody
        }
    }

    private var thinDivider: some View {
        Divider().padding(.horizontal, hPad).padding(.vertical, 8)
    }

    // MARK: Шапка

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                // Логотип: чашка + название; цвет чашки как в строке меню.
                HStack(spacing: 6) {
                    Image(nsImage: MenuBarCup.image(for: model.status))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 15, height: 15)
                    Text("Не спать")
                        .font(titleFont)
                        .foregroundStyle(.primary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Не спать")
                Spacer(minLength: 12)
                if model.canTurnOff {
                    panelButton("Выключить") { model.toggle(false) }
                        .disabled(model.busy)
                }
            }
            Text(statusText)
                .font(captionFont)
                .foregroundStyle(statusColor)
                .fixedSize(horizontal: false, vertical: true)
                .help(statusHelp ?? "")
            if model.status == .foreign {
                quietChipButton("Вернуть обычный сон") {
                    model.forceRestoreSleep()
                }
                .disabled(model.busy)
            }
        }
        .padding(.horizontal, hPad)
        .padding(.top, 2)
    }

    private var statusText: String {
        if model.busy {
            return "Ждем подтверждения…"
        }
        switch model.status {
        case .on:
            if let until = model.deadlineAt, let remaining = model.remaining, remaining > 0 {
                if model.showAbsoluteDeadline {
                    return Fmt.deadlineAbsolute(until)
                }
                return "Осталось \(Fmt.duration(remaining))"
            }
            return "Подтверждено системой"
        case .off:
            return "Обычный сон"
        case .foreign:
            return "Сон выключен не этим приложением"
        case .unknown:
            return "Не удалось подтвердить состояние сна"
        }
    }

    private var statusHelp: String? {
        guard model.status == .on,
              !model.showAbsoluteDeadline,
              let until = model.deadlineAt,
              (model.remaining ?? 0) > 0 else { return nil }
        return Fmt.deadlineAbsolute(until)
    }

    /// Цвет статуса — системные насыщенные тона, в единой семантике со шкалами.
    private var statusColor: Color {
        if model.busy { return .secondary }
        switch model.status {
        case .on: return .green
        case .off: return .secondary
        case .foreign: return .yellow
        case .unknown: return .red
        }
    }

    // MARK: Длительность

    private var durationBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Длительность")
                    .font(captionFont)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                if model.canExtendOneHour {
                    panelButton("Еще +1 ч") { model.extendOneHour() }
                        .disabled(model.busy)
                }
            }
            HStack(spacing: 6) {
                ForEach(model.durations) { d in
                    let isActive = !model.busy && model.canTurnOff && model.duration == d
                        && (model.deadlineAt.map { $0 > Date() } ?? false)
                    Button {
                        model.setDuration(d)
                    } label: {
                        Text(d.rawValue)
                            .font(.subheadline)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .frame(height: chipHeight)
                            .contentShape(Rectangle())
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isActive ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isActive ? Color.accentColor : .clear, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(isActive ? .isSelected : [])
                    .disabled(model.busy || model.status == .foreign || model.status == .unknown)
                }
            }
        }
        .padding(.horizontal, hPad)
    }

    /// Текстовые действия: один кегль, без жирного.
    private func panelButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(bodyFont)
                .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
    }

    /// Спокойная кнопка-чип на всю ширину (для важного действия вроде «Вернуть сон»).
    private func quietChipButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .frame(height: chipHeight)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    // MARK: Метрики

    private var metrics: some View {
        VStack(alignment: .leading, spacing: 12) {
            barRow(
                "Температура",
                model.sample.temperatureC.map { String(format: "%2d °C", Int($0.rounded())) } ?? "—",
                fraction: temperatureFraction,
                fill: .load
            )
            barRow(
                "Процессор",
                model.sample.cpuPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—",
                fraction: cpuFraction,
                fill: .load
            )
            barRow(
                "Память",
                "\(Fmt.gb(model.sample.memUsedBytes)) из \(Fmt.gb(model.sample.memTotalBytes))",
                fraction: memoryFraction,
                fill: .load
            )
            barRow(
                "Батарея",
                model.sample.batteryPercent.map { p in
                    let src: String
                    switch model.sample.charging {
                    case true: src = "от сети"
                    case false: src = "от батареи"
                    case nil: src = "источник неизвестен"
                    }
                    return String(format: "%2d%% · %@", p, src)
                } ?? "—",
                fraction: model.sample.batteryPercent.map { CGFloat($0) / 100 },
                fill: .battery(model.sample.batteryPercent ?? 100)
            )
            if model.lastLidAwakeSeconds != nil || model.lastReason != nil {
                VStack(alignment: .leading, spacing: 4) {
                    // Только пока режим наш (или идет живой замер): иначе цифра быстро устаревает.
                    if model.canTurnOff || model.lidAwakeLive, let lidAwake = model.lastLidAwakeSeconds {
                        let prefix = model.lidAwakeLive
                            ? "Под крышкой без сна"
                            : "Прошлый раз под крышкой"
                        Text("\(prefix): \(Fmt.duration(lidAwake))")
                            .font(captionFont)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if let reason = model.lastReason {
                        Text(reason)
                            .font(captionFont)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, hPad)
    }

    /// Единая метрика: подпись + значение + тонкая шкала.
    private func barRow(_ label: String, _ value: String, fraction: CGFloat?, fill: BarFill) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(captionFont)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Text(value)
                    .font(captionFont.monospacedDigit().weight(.regular))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.trailing)
            }
            if let fraction {
                let f = min(max(fraction, 0), 1)
                GeometryReader { geo in
                    let filled = max(4, geo.size.width * f)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.18))
                        switch fill {
                        case .load:
                            // Градация по всей дорожке, видна только занятая часть:
                            // длина = значение, цвет кончика = состояние.
                            Capsule()
                                .fill(loadGradient)
                                .frame(width: geo.size.width)
                                .mask(
                                    HStack(spacing: 0) {
                                        Rectangle().frame(width: filled)
                                        Spacer(minLength: 0)
                                    }
                                )
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(gloss)
                                        .frame(width: filled)
                                }
                        case .battery(let percent):
                            Capsule()
                                .fill(batteryColor(percent))
                                .frame(width: filled)
                                .overlay(Capsule().fill(gloss))
                        }
                    }
                }
                .frame(height: 4)
            }
        }
    }

    private enum BarFill {
        case load
        case battery(Int)
    }

    /// Насыщенный «светофор» нагрузки: зелёный → жёлтый → красный по всей дорожке.
    private var loadGradient: LinearGradient {
        LinearGradient(
            colors: [.green, .yellow, .red],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    /// Батарея: сплошной цвет по уровню заряда (заряд, а не нагрузка).
    private func batteryColor(_ percent: Int) -> Color {
        if percent < 15 { return .red }
        if percent < 30 { return .yellow }
        return .green
    }

    /// 25…85 °C → 0…1: при обычной работе шкала наполнена, но не врёт (35° уже видно).
    private var temperatureFraction: CGFloat? {
        guard let t = model.sample.temperatureC else { return nil }
        return CGFloat(min(max((t - 25) / 60, 0), 1))
    }

    private var cpuFraction: CGFloat? {
        guard let c = model.sample.cpuPercent else { return nil }
        return CGFloat(min(max(c / 100, 0), 1))
    }

    private var memoryFraction: CGFloat? {
        guard model.sample.memTotalBytes > 0 else { return nil }
        return CGFloat(min(1, Double(sample.memUsedBytes) / Double(sample.memTotalBytes)))
    }

    private var sample: StatsSampler.Sample { model.sample }

    /// Глянцевый блик: светлая полоса сверху капсулы, к низу сходит на нет.
    private var gloss: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.32),
                Color.white.opacity(0.10),
                Color.white.opacity(0.02)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: Мониторинг и низ главного

    private var monitoringRow: some View {
        HStack {
            Spacer(minLength: 0)
            panelButton("Мониторинг системы") { model.openActivityMonitor() }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, hPad)
    }

    private var mainFooter: some View {
        HStack(alignment: .center) {
            panelButton("Настройки") { showSettings = true }
            Spacer(minLength: 12)
            panelButton("Выход") { model.quit() }
        }
        .padding(.horizontal, hPad)
        .padding(.bottom, 2)
        .keyboardShortcut("q", modifiers: .command)
    }

    // MARK: Экран настроек

    private var settingsHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            panelButton("Назад") { showSettings = false }
            Spacer(minLength: 12)
            Text("Настройки")
                .font(titleFont)
                .foregroundStyle(.primary)
            Spacer(minLength: 12)
            Text("Назад")
                .font(bodyFont)
                .hidden()
                .accessibilityHidden(true)
        }
        .padding(.horizontal, hPad)
        .padding(.top, 2)
    }

    private var settingsBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Запускать при входе", isOn: Binding(
                get: { model.launchAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            .font(bodyFont)
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .tint(.accentColor)

            settingsToggleRow(
                title: "Не гасить внешний монитор при закрытой крышке",
                isOn: Binding(
                    get: { model.keepExternalDisplayAwake },
                    set: { model.setKeepExternalDisplayAwake($0) }
                ),
                help: .externalDisplay
            )

            settingsToggleRow(
                title: "Уведомление за 5 минут",
                isOn: Binding(
                    get: { model.timerWarnEnabled },
                    set: { model.setTimerWarnEnabled($0) }
                ),
                help: .timerWarn
            )

            settingsToggleRow(
                title: "Сторож",
                isOn: Binding(
                    get: { model.watchdogInstalled },
                    set: { model.setWatchdogEnabled($0) }
                ),
                help: .watchdog
            )
            .disabled(model.busy)

            HStack(alignment: .center, spacing: 6) {
                Group {
                    if model.sudoersInstalled {
                        Text("Права настроены · без пароля")
                    } else {
                        Text("Пароль при каждом вкл/выкл")
                    }
                }
                .font(captionFont)
                .foregroundStyle(.secondary)
                helpButton(.rights)
                Spacer(minLength: 12)
                if model.sudoersInstalled {
                    panelButton("Убрать права") { model.removeSudoers() }
                        .disabled(model.busy)
                } else {
                    panelButton("Настроить права") { model.installSudoers() }
                        .disabled(model.busy)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Не спать \(appVersion)")
                    .font(captionFont)
                    .foregroundStyle(.secondary)
                Text("Без сети и телеметрии")
                    .font(captionFont)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, hPad)
        .padding(.bottom, 4)
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private func settingsToggleRow(title: String, isOn: Binding<Bool>, help: SettingsHelp) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Toggle(isOn: isOn) {
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
            }
                .font(bodyFont)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .tint(.accentColor)
            helpButton(help)
            Spacer(minLength: 0)
        }
    }

    private func helpButton(_ topic: SettingsHelp) -> some View {
        Button {
            openHelp = openHelp == topic ? nil : topic
        } label: {
            Image(systemName: "info.circle")
                .font(captionFont)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("Справка")
        .popover(isPresented: Binding(
            get: { openHelp == topic },
            set: { if !$0 { openHelp = nil } }
        ), arrowEdge: .bottom) {
            Text(topic.text)
                .font(.callout)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .padding(12)
                .frame(width: 248, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
