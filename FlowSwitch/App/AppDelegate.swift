import AppKit
import ApplicationServices

// Private SPI: stable since 10.10, only way to get CGWindowID from AXUIElement
@_silgen_name("_AXUIElementGetWindow") @discardableResult
private func _AXUIElementGetWindow(_ element: AXUIElement, _ idOut: UnsafeMutablePointer<CGWindowID>) -> AXError

// Splits on any dash variant and returns the last segment trimmed.
// Covers Unicode dashes + plain ASCII hyphen-minus.
private let dashCharacters = CharacterSet(charactersIn: "\u{2010}\u{2011}\u{2012}\u{2013}\u{2014}\u{2015}\u{2212}\u{FE58}\u{FE63}\u{FF0D}-")

private func cleanWindowTitle(_ raw: String) -> String {
    let parts = raw.components(separatedBy: dashCharacters)
    guard parts.count > 1, let last = parts.last else { return raw }
    let trimmed = last.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? raw : trimmed
}

// MARK: - Window entry

struct WindowEntry {
    let pid: pid_t
    let appName: String
    let rawTitle: String      // original, uncleaned
    let windowTitle: String   // already cleaned
    let icon: NSImage?
    let windowID: CGWindowID
    let axWindow: AXUIElement
}

// MARK: - App delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var recentWindows: [WindowEntry] = []   // time-ordered, newest first (used for F18+2)
    private var menuSnapshot: [WindowEntry] = []    // alphabetically sorted snapshot built at menu-open time
    private var axObservers: [pid_t: AXObserver] = [:]
    fileprivate var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    fileprivate var f18Down = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        observeWorkspace()
        installHotkey()
    }

    // MARK: - Status item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "square.2.layers.3d", accessibilityDescription: "Switcher")
        statusItem.button?.image?.isTemplate = true
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    // MARK: - Workspace observation

    private func observeWorkspace() {
        for app in NSWorkspace.shared.runningApplications { attach(to: app) }

        let nc = NSWorkspace.shared.notificationCenter

        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.attach(to: app) }
        }

        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                self?.axObservers.removeValue(forKey: pid)
                self?.recentWindows.removeAll { $0.pid == pid }
            }
        }

        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.recordFocus(pid: app.processIdentifier) }
        }
    }

    private func attach(to app: NSRunningApplication) {
        let pid = app.processIdentifier
        // Only track regular apps that have windows; skip accessory/background processes
        guard pid > 0,
              pid != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular,
              axObservers[pid] == nil else { return }

        var observer: AXObserver?
        guard AXObserverCreate(pid, axCallback, &observer) == .success, let obs = observer else { return }

        let appEl = AXUIElementCreateApplication(pid)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(obs, appEl, kAXFocusedWindowChangedNotification as CFString, selfPtr)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        axObservers[pid] = obs
    }

    // MARK: - Record focus

    fileprivate func recordFocus(pid: pid_t) {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid }),
              app.activationPolicy == .regular,
              app.bundleIdentifier != finderBundleID else { return }

        let appEl = AXUIElementCreateApplication(pid)
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &val) == .success,
              let val else { return }
        let axWindow = val as! AXUIElement

        var titleRef: CFTypeRef?
        let rawTitle: String
        if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success,
           let t = titleRef as? String, !t.isEmpty {
            rawTitle = t
        } else {
            rawTitle = app.localizedName ?? "Unknown"
        }

        var windowID: CGWindowID = 0
        _AXUIElementGetWindow(axWindow, &windowID)

        let entry = WindowEntry(
            pid: pid,
            appName: app.localizedName ?? "Unknown",
            rawTitle: rawTitle,
            windowTitle: cleanWindowTitle(rawTitle),
            icon: app.icon,
            windowID: windowID,
            axWindow: axWindow
        )

        recentWindows.removeAll { e in
            windowID != 0 ? e.windowID == windowID : CFEqual(e.axWindow, axWindow)
        }
        recentWindows.insert(entry, at: 0)
        if recentWindows.count > 20 { recentWindows.removeLast() }
    }

    // MARK: - Hotkey (F18 = key code 79)

    private func installHotkey() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(opts) else { return }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: eventTapCB, userInfo: selfPtr
        ) else { return }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    fileprivate func onKeyDown(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        // Swallow Cmd+Tab so the macOS app switcher never fires
        if keyCode == 48 && flags.contains(.maskCommand) {
            NSSound.beep()
            return true
        }
        switch keyCode {
        case 79:               // F18
            f18Down = true
            return true
        case 18 where f18Down: // F18+1 — open menu
            statusItem.button?.performClick(nil)
            return true
        case 19 where f18Down: // F18+2 — instant previous window
            switchToPrevious()
            return true
        default:
            return false
        }
    }

    fileprivate func onKeyUp(keyCode: CGKeyCode) -> Bool {
        if keyCode == 79 { f18Down = false; return true }
        return false
    }

    // MARK: - Switch actions

    fileprivate func switchToPrevious() {
        pruneClosedWindows()
        guard recentWindows.count >= 2 else { return }
        activate(entry: recentWindows[1])
    }

    // Drop entries whose window has since been closed. The AX element goes
    // invalid once its window is gone, even while the owning app keeps running.
    private func pruneClosedWindows() {
        recentWindows.removeAll { entry in
            var val: CFTypeRef?
            return AXUIElementCopyAttributeValue(entry.axWindow, kAXRoleAttribute as CFString, &val) == .invalidUIElement
        }
    }

    private func activate(entry: WindowEntry) {
        AXUIElementPerformAction(entry.axWindow, kAXRaiseAction as CFString)
        NSRunningApplication(processIdentifier: entry.pid)?.activate()
    }

    @objc func activateWindow(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx < menuSnapshot.count else { return }
        activate(entry: menuSnapshot[idx])
    }

    @objc func activatePreviousFromMenu(_ sender: NSMenuItem) {
        switchToPrevious()
    }

    // MARK: - Finder

    @objc func activateFinder(_ sender: NSMenuItem) {
        guard let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == finderBundleID }) else {
            NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()))
            return
        }
        finder.activate()
        // Finder is always running but may have no browse window — open one if needed.
        if !finderHasVisibleWindow(pid: finder.processIdentifier) {
            NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()))
        }
    }

    private func finderHasVisibleWindow(pid: pid_t) -> Bool {
        let el = AXUIElementCreateApplication(pid)
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &val) == .success,
              let windows = val as? [AXUIElement] else { return false }
        for w in windows {
            var sub: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &sub) == .success,
               let s = sub as? String, s == (kAXStandardWindowSubrole as String) {
                return true
            }
        }
        return false
    }
}

// MARK: - Menu delegate

private let switchKeys = Array("arstneio")
private let finderBundleID = "com.apple.finder"

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        pruneClosedWindows()
        // Sort alphabetically by app name, then window title
        menuSnapshot = recentWindows.sorted {
            if $0.appName != $1.appName { return $0.appName < $1.appName }
            return $0.windowTitle < $1.windowTitle
        }

        menu.removeAllItems()

        let visibleEntries = Array(menuSnapshot.prefix(switchKeys.count))
        let labelCounts: [String: Int] = visibleEntries.reduce(into: [:]) { counts, e in
            let key = "\(e.appName) · \(e.windowTitle)"
            counts[key, default: 0] += 1
        }

        for (i, entry) in visibleEntries.enumerated() {
            let key = String(switchKeys[i])
            let baseLabel = "\(entry.appName) · \(entry.windowTitle)"
            let label: String
            if labelCounts[baseLabel, default: 0] > 1, entry.rawTitle != entry.windowTitle {
                let extra = String(entry.rawTitle.prefix(35))
                let suffix = extra.count < entry.rawTitle.count ? "\(extra)…" : extra
                label = "\(baseLabel)  \(suffix)"
            } else {
                label = baseLabel
            }

            let item = NSMenuItem(title: label, action: #selector(activateWindow(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = []
            item.tag = i
            if let icon = entry.icon {
                let img = icon.copy() as! NSImage
                img.size = NSSize(width: 16, height: 16)
                item.image = img
            }
            menu.addItem(item)
        }

        if menuSnapshot.isEmpty {
            menu.addItem(NSMenuItem(title: "Focus some windows to populate this list", action: nil, keyEquivalent: ""))
        }

        // Finder lives at the end of the app list, always available via Q.
        let finderItem = NSMenuItem(title: "Finder", action: #selector(activateFinder(_:)), keyEquivalent: "q")
        finderItem.keyEquivalentModifierMask = []
        if let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == finderBundleID }),
           let icon = finder.icon {
            let img = icon.copy() as! NSImage
            img.size = NSSize(width: 16, height: 16)
            finderItem.image = img
        }
        menu.addItem(finderItem)

        menu.addItem(.separator())

        // Space = same as F18+2
        let prevItem = NSMenuItem(title: "Previous window", action: #selector(activatePreviousFromMenu(_:)), keyEquivalent: " ")
        prevItem.keyEquivalentModifierMask = []
        menu.addItem(prevItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
    }
}

// MARK: - C callbacks (run on main runloop)

private let axCallback: AXObserverCallback = { _, element, _, refcon in
    guard let refcon else { return }
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()
    MainActor.assumeIsolated { delegate.recordFocus(pid: pid) }
}

private let eventTapCB: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { if let tap = delegate.eventTap { CGEvent.tapEnable(tap: tap, enable: true) } }
        return Unmanaged.passUnretained(event)
    }
    let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags
    let consumed = MainActor.assumeIsolated {
        type == .keyDown ? delegate.onKeyDown(keyCode: keyCode, flags: flags) : delegate.onKeyUp(keyCode: keyCode)
    }
    return consumed ? nil : Unmanaged.passUnretained(event)
}
