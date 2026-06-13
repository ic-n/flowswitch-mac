# FlowSwitch

A personal macOS window switcher. Lives in the menu bar. Shows your most recently focused windows sorted by recency. No screenshots, no Dock icon.

## Requirements

- macOS Tahoe 26.2+
- Xcode 26+

## Setup

1. Open the folder in Xcode:
   ```
   open FlowSwitch
   ```
   Or build from terminal:
   ```
   swift build -c release
   ```

2. On first launch, grant **Accessibility** access when prompted:
   System Settings → Privacy & Security → Accessibility → FlowSwitch ✓

   This is required for:
   - Tracking which window you focused (AXObserver)
   - Capturing global hotkeys (CGEventTap)

## Hotkeys

| Shortcut | Action |
|---|---|
| F19 + 1 | Open switcher overlay |
| F19 + 2 | Jump to previous window instantly |
| ⌥Tab | Open switcher (if interceptAltTab = true in HotkeyEngine.swift) |

Inside the overlay:
| Key | Action |
|---|---|
| ← → | Navigate tiles |
| ↵ | Switch to selected window |
| Esc / click outside | Dismiss |

## Architecture

```
AppDelegate
├── WindowTracker          — AXObserver on every app, maintains recency log
├── HotkeyEngine           — CGEventTap, F19 chord detection, ⌥Tab interception
└── OverlayController
    ├── SwitcherPanel      — NSPanel (non-activating, floating, liquid glass blur)
    └── SwitcherView       — SwiftUI, keyboard nav, window tiles
```

## Customization

**Change hotkeys** — edit `KeyCode` enum in `HotkeyEngine.swift`

**Disable ⌥Tab interception** — set `interceptAltTab = false` in `HotkeyEngine.swift`
(Then remap ⌥Tab → something else in System Settings → Keyboard → Keyboard Shortcuts if needed)

**Log size** — `if recencyLog.count > 20` in `WindowTracker.swift`

**Liquid glass material** — the `NSVisualEffectView` in `OverlayController.swift` uses `.hudWindow`
for now. Once Tahoe SDK exposes `.liquidGlass` publicly, swap the material there.

## Known limitations

- `_AXUIElementGetWindow` is a private-but-stable API used to get CGWindowIDs from AX elements.
  It's been in macOS since 10.10 and is used by many third-party switchers. No App Store, no problem.
- AX observers on some sandboxed apps (certain system utilities) silently fail — those windows
  just won't appear in the log until you interact with them normally.
