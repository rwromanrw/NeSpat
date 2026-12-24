import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - Окна экрана ноутбука при закрытии крышки

/// Пока крышка открыта, запоминает окна на встроенном экране.
/// При закрытии сворачивает только их, чтобы macOS не перенесла их на HDMI.
final class LidWindowKeeper: @unchecked Sendable {
    static let shared = LidWindowKeeper()

    private struct SavedWindow {
        let pid: pid_t
        let title: String
        let position: CGPoint
        let size: CGSize
    }

    private var remembered: [SavedWindow] = []
    private var hidden: [SavedWindow] = []
    private var lidWasClosed = false
    private var timer: Timer?
    private var started = false
    private var askedForAccess = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        CGDisplayRegisterReconfigurationCallback(lidWindowDisplayCallback, nil)
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    func requestAccessIfNeeded() {
        guard Prefs.keepExternalDisplayAwake else { return }
        if AXIsProcessTrusted() { return }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        guard !askedForAccess else { return }
        askedForAccess = true
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "Нужен Универсальный доступ"
            alert.informativeText = "Без него окна с экрана ноутбука при закрытии крышки переедут на внешний монитор. Открой Системные настройки → Конфиденциальность и безопасность → Универсальный доступ и включи «Не спать»."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Открыть настройки")
            alert.addButton(withTitle: "Позже")
            if alert.runModal() == .alertFirstButtonReturn {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    fileprivate func handleDisplay(_ display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        guard CGDisplayIsBuiltin(display) != 0 else { return }
        if flags.contains(.beginConfigurationFlag) {
            hideRememberedIfNeeded()
        }
        if flags.contains(.addFlag) {
            restoreHiddenSoon()
        }
    }

    private func tick() {
        let closed = PowerInfo.lidClosed() == true
        if closed {
            if !lidWasClosed {
                hideRememberedIfNeeded()
            }
            lidWasClosed = true
            return
        }
        if lidWasClosed {
            restoreHiddenSoon()
        }
        lidWasClosed = false
        if shouldProtect {
            remembered = snapshotBuiltinWindows()
        } else {
            remembered = []
        }
    }

    private var shouldProtect: Bool {
        Prefs.keepExternalDisplayAwake
            && PowerInfo.hasExternalDisplay()
            && PowerInfo.lidClosed() != true
    }

    private func hideRememberedIfNeeded() {
        guard Prefs.keepExternalDisplayAwake,
              PowerInfo.hasExternalDisplay() else { return }
        guard AXIsProcessTrusted() else {
            requestAccessIfNeeded()
            return
        }
        if remembered.isEmpty {
            remembered = snapshotBuiltinWindows()
        }
        guard !remembered.isEmpty else { return }
        for item in remembered {
            setMinimized(item, minimized: true)
        }
        hidden = remembered
    }

    private func restoreHiddenSoon() {
        let items = hidden
        hidden = []
        guard !items.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            for item in items {
                self.setMinimized(item, minimized: false)
                self.restoreFrame(item)
            }
        }
    }

    private func snapshotBuiltinWindows() -> [SavedWindow] {
        guard let builtin = builtinDisplayBounds() else { return [] }
        var result: [SavedWindow] = []
        let selfPid = pid_t(ProcessInfo.processInfo.processIdentifier)
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid != 0, pid != selfPid else { continue }
            guard app.activationPolicy == .regular else { continue }
            let axApp = AXUIElementCreateApplication(pid)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement] else { continue }
            for window in windows {
                guard let frame = windowFrame(window) else { continue }
                guard frame.width >= 80, frame.height >= 60 else { continue }
                guard frame.intersects(builtin) else { continue }
                if isMinimized(window) { continue }
                result.append(SavedWindow(
                    pid: pid,
                    title: windowTitle(window),
                    position: frame.origin,
                    size: frame.size
                ))
            }
        }
        return result
    }

    private func builtinDisplayBounds() -> CGRect? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        for id in ids where CGDisplayIsBuiltin(id) != 0 {
            return CGDisplayBounds(id)
        }
        return nil
    }

    private func setMinimized(_ item: SavedWindow, minimized: Bool) {
        guard let window = findWindow(item) else { return }
        let value: CFBoolean = minimized ? kCFBooleanTrue : kCFBooleanFalse
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, value)
    }

    private func restoreFrame(_ item: SavedWindow) {
        guard let window = findWindow(item) else { return }
        var position = item.position
        var size = item.size
        if let positionValue = AXValueCreate(.cgPoint, &position) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
        }
        if let sizeValue = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        }
    }

    private func findWindow(_ item: SavedWindow) -> AXUIElement? {
        let app = AXUIElementCreateApplication(item.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        if !item.title.isEmpty {
            let titled = windows.filter { windowTitle($0) == item.title }
            if titled.count == 1 { return titled[0] }
            for window in titled {
                guard let frame = windowFrame(window) else { continue }
                if abs(frame.width - item.size.width) < 12, abs(frame.height - item.size.height) < 12 {
                    return window
                }
            }
        }
        for window in windows {
            guard let frame = windowFrame(window) else { continue }
            if abs(frame.origin.x - item.position.x) < 8,
               abs(frame.origin.y - item.position.y) < 8 {
                return window
            }
        }
        let sameSize = windows.filter { window in
            guard let frame = windowFrame(window) else { return false }
            return abs(frame.width - item.size.width) < 12 && abs(frame.height - item.size.height) < 12
        }
        return sameSize.count == 1 ? sameSize[0] : nil
    }

    private func isMinimized(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value) == .success else {
            return false
        }
        return (value as? Bool) ?? false
    }

    private func windowTitle(_ window: AXUIElement) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &value) == .success else { return "" }
        return value as? String ?? ""
    }

    private func windowFrame(_ window: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID(),
              AXValueGetValue(unsafeBitCast(positionValue, to: AXValue.self), .cgPoint, &position),
              AXValueGetValue(unsafeBitCast(sizeValue, to: AXValue.self), .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }
}

private func lidWindowDisplayCallback(
    display: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    let handle = {
        LidWindowKeeper.shared.handleDisplay(display, flags: flags)
    }
    if Thread.isMainThread {
        handle()
    } else {
        DispatchQueue.main.sync(execute: handle)
    }
}
