import AppKit
import ApplicationServices

// Private SPI: stable since 10.10, only way to get CGWindowID from AXUIElement
@_silgen_name("_AXUIElementGetWindow") @discardableResult
private func _AXUIElementGetWindow(_ element: AXUIElement, _ idOut: UnsafeMutablePointer<CGWindowID>) -> AXError

// MARK: - Window entry

struct WindowEntry {
    let pid: pid_t
    let appName: String
    let windowTitle: String
    let icon: NSImage?
    let windowID: CGWindowID
    let axWindow: AXUIElement
}

// MARK: - App delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var recentWindows: [WindowEntry] = []
    private var axObservers: [pid_t: AXObserver] = [:]
    fileprivate var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    fileprivate var f19Down = false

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
        // Attach AX observer to every already-running app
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

        // Also record focused window whenever the active app changes
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.recordFocus(pid: app.processIdentifier) }
        }
    }

    private func attach(to app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier, axObservers[pid] == nil else { return }

        var observer: AXObserver?
        guard AXObserverCreate(pid, axCallback, &observer) == .success, let obs = observer else { return }

        let appEl = AXUIElementCreateApplication(pid)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        // kAXFocusedWindowChangedNotification fires when the focused window changes within the app
        AXObserverAddNotification(obs, appEl, kAXFocusedWindowChangedNotification as CFString, selfPtr)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        axObservers[pid] = obs
    }

    // MARK: - Record focus

    fileprivate func recordFocus(pid: pid_t) {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid }) else { return }

        let appEl = AXUIElementCreateApplication(pid)
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &val) == .success,
              let val else { return }
        let axWindow = val as! AXUIElement

        var titleRef: CFTypeRef?
        let title: String
        if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success,
           let t = titleRef as? String, !t.isEmpty {
            title = t
        } else {
            title = app.localizedName ?? "Unknown"
        }

        var windowID: CGWindowID = 0
        _AXUIElementGetWindow(axWindow, &windowID)

        let entry = WindowEntry(
            pid: pid,
            appName: app.localizedName ?? "Unknown",
            windowTitle: title,
            icon: app.icon,
            windowID: windowID,
            axWindow: axWindow
        )

        // Deduplicate by windowID (or by AXUIElement identity if windowID is unavailable)
        recentWindows.removeAll { e in
            windowID != 0 ? e.windowID == windowID : CFEqual(e.axWindow, axWindow)
        }
        recentWindows.insert(entry, at: 0)
        if recentWindows.count > 9 { recentWindows.removeLast() }
    }

    // MARK: - Hotkey (F19 = key code 80)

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

    fileprivate func onKeyDown(keyCode: CGKeyCode) -> Bool {
        if keyCode == 80 {  // F19
            f19Down = true
            statusItem.button?.performClick(nil)
            return true
        }
        // While F19 is held, eat all other keypresses so they don't race into the open menu
        return f19Down
    }

    fileprivate func onKeyUp(keyCode: CGKeyCode) -> Bool {
        if keyCode == 80 { f19Down = false; return true }
        return false
    }

    // MARK: - Activate window

    @objc func activateWindow(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx < recentWindows.count else { return }
        let entry = recentWindows[idx]
        AXUIElementPerformAction(entry.axWindow, kAXRaiseAction as CFString)
        NSRunningApplication(processIdentifier: entry.pid)?.activate()
    }
}

// MARK: - Menu delegate

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        for (i, entry) in recentWindows.prefix(7).enumerated() {
            // Show "App — Window Title" when they differ, otherwise just "App"
            let label = entry.windowTitle == entry.appName
                ? entry.appName
                : "\(entry.appName) — \(entry.windowTitle)"

            let item = NSMenuItem(title: label, action: #selector(activateWindow(_:)), keyEquivalent: "\(i + 1)")
            item.keyEquivalentModifierMask = []   // plain number, no modifier needed
            item.tag = i
            if let icon = entry.icon {
                let img = icon.copy() as! NSImage
                img.size = NSSize(width: 16, height: 16)
                item.image = img
            }
            menu.addItem(item)
        }

        if recentWindows.isEmpty {
            menu.addItem(NSMenuItem(title: "Focus some windows to populate this list", action: nil, keyEquivalent: ""))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
}

// MARK: - C callbacks (both run on the main runloop)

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
    let consumed = MainActor.assumeIsolated {
        type == .keyDown
            ? delegate.onKeyDown(keyCode: keyCode)
            : delegate.onKeyUp(keyCode: keyCode)
    }
    return consumed ? nil : Unmanaged.passUnretained(event)
}
