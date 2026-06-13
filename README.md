<img src="flowswitch-iOS-Default-128x128@1x.png" width="80" alt="FlowSwitch" />

# FlowSwitch

Keyboard-first window switcher for macOS. Lives in the menu bar. No Dock icon.

- **F18+1** — open the switcher menu, press a home-row key to jump to that window
- **F18+2** — instantly flip to the previous window (no menu)
- **Space** (while menu is open) — same as F18+2

Windows are sorted alphabetically by app, then by title. Browser tab titles are trimmed at the last dash so you see the page name, not the browser name.

<img src="Screenshot 2026-06-13 at 9.01.57 PM.png">

---

## Install

**Requirements:** macOS Tahoe 26.2+, Xcode command-line tools (`xcode-select --install`)

```sh
git clone <this repo>
cd WindowArc
swift build -c release
cp .build/release/FlowSwitch FlowSwitch.app/Contents/MacOS/FlowSwitch
open FlowSwitch.app
```

On first launch grant **Accessibility** permission when prompted — System Settings → Privacy & Security → Accessibility. Relaunch after granting.

**Auto-start on login:** drag `FlowSwitch.app` to `/Applications`, then add it under System Settings → General → Login Items.

---

## Keyboard layout

The picker keys are **a r s t n e i o** — the Colemak home row. On Colemak your left hand rests on `a r s t` and your right on `n e i o`, so switching to any of the 8 most recent windows costs exactly one keypress with zero hand movement.

If you use QWERTY or another layout, change the key sequence in `FlowSwitch/App/AppDelegate.swift`:

```swift
private let switchKeys = Array("arstneio")
//                                 ↑ replace with your own home row or preference
```

Then rebuild:

```sh
swift build -c release && cp .build/release/FlowSwitch FlowSwitch.app/Contents/MacOS/FlowSwitch
```

---

## QMK / VIA setup

FlowSwitch listens for **F18** as its trigger key. F18 is not printed on any physical key — you assign it yourself in firmware, which makes it a completely safe dead modifier with zero conflicts.

### The idea

Pick a key your palm already rests on. A natural choice is **right Command** — most layouts never use it and it sits right where your right thumb already is. Map it to a macro that sends `F18 → 1` (open) or `F18 → 2` (instant switch).

### VIA (no-code, GUI)

1. Open [usevia.app](https://usevia.app) and load your keyboard.
2. Navigate to the key you want to repurpose (e.g. right Command).
3. Assign it to **Macro**.
4. In the macro editor create two macros:

   | Macro | Keys      | Effect                  |
   | ----- | --------- | ----------------------- |
   | M0    | `F18` `1` | Open switcher           |
   | M1    | `F18` `2` | Instant previous window |

5. Assign M0 to your chosen key. Assign M1 to a second key if you want instant-switch on its own key, or skip it and use Space inside the open menu instead.

> Use **tap** actions (not down/up pairs). A ~10 ms delay between F18 and the digit is fine — FlowSwitch tracks key-down state so the timing is not tight.

### QMK (keymap.c)

```c
enum custom_keycodes {
    SW_OPEN = SAFE_RANGE,  // open switcher
    SW_PREV,               // instant previous window
};

bool process_record_user(uint16_t keycode, keyrecord_t *record) {
    if (record->event.pressed) {
        switch (keycode) {
            case SW_OPEN:
                SEND_STRING(SS_TAP(X_F18) SS_TAP(X_1));
                return false;
            case SW_PREV:
                SEND_STRING(SS_TAP(X_F18) SS_TAP(X_2));
                return false;
        }
    }
    return true;
}
```

Then in your layer:

```c
// Replace right Command entirely:
[BASE] = LAYOUT( ..., SW_OPEN, ... )

// Or tap = open switcher, hold = right Cmd:
[BASE] = LAYOUT( ..., MT(MOD_RGUI, SW_OPEN), ... )
```

---

## Customization

**Change trigger key** — `F18` is keycode `79`. To use F19 instead, change `79` to `80` in `AppDelegate.swift` (three places: two `case 79` and one `if keyCode == 79`).

**Change the number of shown windows** — `switchKeys` array length controls the cap (currently 8).

**Window history size** — `if recentWindows.count > 20` in `recordFocus`.

---

## Uninstall

```sh
pkill FlowSwitch
rm -rf FlowSwitch.app
```

Remove from Login Items in System Settings if you added it there.
