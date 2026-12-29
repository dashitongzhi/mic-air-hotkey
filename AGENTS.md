# MicAirHotkey Project Instructions

> Keep this file lean (≤50 lines). Single-file zero-dependency macOS menu bar utility in Swift.

## Architecture
- `main.swift` : Complete Swift implementation (`IOHIDManager` interception, multi-IME detection, CoreAudio sync, AX text-settle & auto-send)
- `build.sh` : Compiles and packages `MicAirHotkey.app` (defaults to `~/Applications/MicAirHotkey.app`, override via `APP_DIR`)
- `Distribution/mic-air-hotkey.rb.in` : Homebrew Cask template for local source build
- `README.md` / `使用说明.md` : Public and Chinese usage docs

## Verification Commands
- `swiftc -typecheck main.swift` : Fast syntax & type check without overwriting installed app
- `APP_DIR=/tmp/MicAirHotkey-test.app bash build.sh` : Full build verification in isolated temp bundle

## Model & Review Routing
- Daily coding & bug fixes : `gemini-4-neon` (Medium) + `diagnosing-bugs` skill
- Low-level HID / CoreAudio / AX architecture : `Astra` (`codex`)
- Fresh Eyes review : Cross-check timing/debounce/focus-guard changes before installing over `~/Applications/MicAirHotkey.app`

## Non-Negotiable Rules
1. Zero external dependencies: stick to native macOS frameworks (`Cocoa`, `IOKit`, `CoreAudio`, `Carbon`, `ApplicationServices`).
2. Privacy-first logging: never log dictated text content to `~/Library/Logs/MicAirHotkey.log` (events & char counts only).
3. Protect input safety: never intercept built-in Mac keyboard or unrelated external keyboard volume keys; cancel auto-Return on focus/app switch.
4. Keep single-recording IME lock intact (start key == stop key) and reset cleanly on sleep/disconnect/IME switch.
