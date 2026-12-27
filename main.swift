import Foundation
import AppKit
import Carbon
import CoreAudio
import IOKit.hid
import IOKit.hidsystem
import CoreGraphics
import ApplicationServices

private let targetVendorID = 0x10d6   // 4310 (Actions / Insta360 Mic Air RX)
private let targetProductID = 0x4803  // 18435
private let usagePageConsumer: UInt32 = 0x0C
private let usageVolumeIncrement: UInt32 = 0xE9
private let triggerSelectionDefaultsKey = "MicAirHotkeyTriggerSelection"
private let lastMatchedTriggerDefaultsKey = "MicAirHotkeyLastMatchedTrigger"
private let autoDefaultInputDefaultsKey = "MicAirHotkeyAutoDefaultInput"
private let launchAgentLabel = "com.kral.mic-air-hotkey"

private let logFilePath: String = {
    let configured = ProcessInfo.processInfo.environment["MIC_AIR_HOTKEY_LOG_PATH"]
    let path = configured?.isEmpty == false
        ? configured!
        : NSHomeDirectory() + "/Library/Logs/MicAirHotkey.log"
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return path
}()

private let launchAgentPath: String = {
    NSHomeDirectory() + "/Library/LaunchAgents/\(launchAgentLabel).plist"
}()

private let logQueue = DispatchQueue(label: "com.kral.mic-air-hotkey.log")
private let keyEventQueue = DispatchQueue(label: "com.kral.mic-air-hotkey.key-events", qos: .userInteractive)
private let logDateFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()
private let maxLogBytes: UInt64 = 1_048_576
private let keepLogBytes: Int = 262_144

private func canPostSyntheticEvents() -> Bool {
    if #available(macOS 10.15, *) {
        return CGPreflightPostEventAccess()
    }
    return AXIsProcessTrusted()
}

private func normalizedMouseButton(_ value: Int) -> Int {
    [0, 3, 4].contains(value) ? value : 4
}

private func trimLogFileIfNeeded() {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: logFilePath),
          let size = (attrs[.size] as? NSNumber)?.uint64Value,
          size > maxLogBytes,
          let data = try? Data(contentsOf: URL(fileURLWithPath: logFilePath)) else {
        return
    }
    let startIdx = max(0, data.count - keepLogBytes)
    var tail = data.subdata(in: startIdx..<data.count)
    if let newlineIdx = tail.firstIndex(of: 0x0A), newlineIdx + 1 < tail.count {
        tail = tail.subdata(in: (newlineIdx + 1)..<tail.count)
    }
    try? tail.write(to: URL(fileURLWithPath: logFilePath), options: .atomic)
}

private func log(_ message: String) {
    logQueue.sync {
        let line = "[\(logDateFormatter.string(from: Date()))] \(message)"
        print(line)
        fflush(stdout)
        trimLogFileIfNeeded()
        if let data = (line + "\n").data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logFilePath),
               let handle = FileHandle(forWritingAtPath: logFilePath) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: URL(fileURLWithPath: logFilePath), options: .atomic)
            }
        }
    }
}

private enum HotkeyMode: String, CaseIterable {
    case toggleAndSend = "auto-send"
    case toggleOnly = "toggle-only"

    var title: String { self == .toggleAndSend ? "说停即发" : "仅开关语音" }
}

private enum PressSource: String, CaseIterable {
    case mic = "MicAirHotkeyMode"
    case mouse = "MicAirHotkeyMouseMode"

    var title: String { self == .mic ? "麦克风侧键" : "鼠标侧键" }

    func mode(in defaults: UserDefaults = .standard) -> HotkeyMode {
        defaults.string(forKey: rawValue).flatMap(HotkeyMode.init(rawValue:)) ?? .toggleAndSend
    }

    static func migrateModes(in defaults: UserDefaults = .standard) {
        if defaults.object(forKey: mouse.rawValue) == nil {
            defaults.set(mic.mode(in: defaults).rawValue, forKey: mouse.rawValue)
        }
    }
}

private enum VoiceTrigger: String {
    case doubaoFn = "doubao-fn"
    case wetypeControl = "wetype-control"
    case chatterflyOption = "chatterfly-option"
    case chatterflyRightOption = "chatterfly-right-option"
    case appleDictation = "apple-dictation"

    var displayName: String {
        switch self {
        case .doubaoFn: return "豆包输入法 (Fn)"
        case .wetypeControl: return "微信输入法 (Control)"
        case .chatterflyOption: return "Chatterfly (左 Option)"
        case .chatterflyRightOption: return "Chatterfly (右 Option)"
        case .appleDictation: return "Apple 听写 (F5)"
        }
    }

    var virtualKey: CGKeyCode {
        switch self {
        case .doubaoFn: return 63
        case .wetypeControl: return 59
        case .chatterflyOption: return 58
        case .chatterflyRightOption: return 61
        case .appleDictation: return 176
        }
    }

    var isModifierKey: Bool {
        switch self {
        case .appleDictation:
            return false
        case .doubaoFn, .wetypeControl, .chatterflyOption, .chatterflyRightOption:
            return true
        }
    }

    var downFlags: CGEventFlags {
        switch self {
        case .doubaoFn:
            return .maskSecondaryFn
        case .wetypeControl:
            return [.maskControl, CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))]
        case .chatterflyOption:
            return [.maskAlternate, CGEventFlags(rawValue: UInt64(NX_DEVICELALTKEYMASK))]
        case .chatterflyRightOption:
            return [.maskAlternate, CGEventFlags(rawValue: UInt64(NX_DEVICERALTKEYMASK))]
        case .appleDictation:
            return []
        }
    }

    var logicalModifierFlag: CGEventFlags {
        switch self {
        case .doubaoFn:
            return .maskSecondaryFn
        case .wetypeControl:
            return .maskControl
        case .chatterflyOption, .chatterflyRightOption:
            return .maskAlternate
        case .appleDictation:
            return []
        }
    }

    func matchesPhysicalKeyCode(_ keyCode: CGKeyCode) -> Bool {
        switch self {
        case .doubaoFn:
            return keyCode == 63
        case .wetypeControl:
            return keyCode == 59 || keyCode == 62
        case .chatterflyOption:
            return keyCode == 58
        case .chatterflyRightOption:
            return keyCode == 61
        case .appleDictation:
            return keyCode == 176
        }
    }
}

private enum TriggerSelection: String {
    case auto = "auto"
    case doubaoFn = "doubao-fn"
    case wetypeControl = "wetype-control"
    case chatterflyOption = "chatterfly-option"
    case chatterflyRightOption = "chatterfly-right-option"
    case appleDictation = "apple-dictation"

    var fixedTrigger: VoiceTrigger? {
        switch self {
        case .auto: return nil
        case .doubaoFn: return .doubaoFn
        case .wetypeControl: return .wetypeControl
        case .chatterflyOption: return .chatterflyOption
        case .chatterflyRightOption: return .chatterflyRightOption
        case .appleDictation: return .appleDictation
        }
    }
}

private func tisStringProperty(_ source: TISInputSource, _ key: CFString) -> String {
    guard let raw = TISGetInputSourceProperty(source, key) else { return "" }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
}

private func detectCurrentInputMethodTrigger() -> (trigger: VoiceTrigger?, sourceID: String) {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
        return (nil, "")
    }
    let sourceID = tisStringProperty(source, kTISPropertyInputSourceID)
    let bundleID = tisStringProperty(source, kTISPropertyBundleID)
    let combined = "\(sourceID) \(bundleID)".lowercased()

    if combined.contains("com.bytedance.inputmethod.doubaoime") || combined.contains("doubaoime") {
        return (.doubaoFn, sourceID)
    }
    if combined.contains("com.apple.keylayout.abc") {
        // ABC is a layout, not a voice IME. Keep the most recently matched
        // voice trigger so switching to English does not silently change the
        // user's configured dictation shortcut.
        return (nil, sourceID)
    }
    if combined.contains("com.tencent.inputmethod.wetype") || combined.contains("wetype") {
        return (.wetypeControl, sourceID)
    }
    if combined.contains("com.tencent.inputmethod.chatterfly") || combined.contains("chatterfly") {
        return (.chatterflyOption, sourceID)
    }
    if combined.contains("com.apple.inputmethod.scim") || combined.contains("com.apple.inputmethod.tcim") {
        return (.appleDictation, sourceID)
    }
    return (nil, sourceID)
}

private func sameCFRange(_ lhs: CFRange?, _ rhs: CFRange?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): return true
    case let (left?, right?): return left.location == right.location && left.length == right.length
    default: return false
    }
}

private struct TextSnapshot: Equatable {
    let text: String?
    let charCount: Int?
    let appPID: pid_t
    let element: AXUIElement
    let role: String
    let subrole: String
    let selectedRange: CFRange?
    let isRangeSettable: Bool

    static func == (lhs: TextSnapshot, rhs: TextSnapshot) -> Bool {
        lhs.text == rhs.text && lhs.charCount == rhs.charCount
    }

    func isSameFocus(as other: TextSnapshot) -> Bool {
        appPID == other.appPID && CFEqual(element, other.element)
    }

    var isNonEmpty: Bool {
        if let text = text { return !text.isEmpty }
        if let charCount = charCount { return charCount > 0 }
        return false
    }

    var isEmptyTextInput: Bool {
        if let text = text {
            let emptyChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{200B}\u{FEFF}"))
            return text.trimmingCharacters(in: emptyChars).isEmpty
        }
        if let charCount = charCount {
            // AXNumberOfCharactersAttribute reports zero for an empty text
            // input. A single character is real user content and must never
            // be treated as empty merely because AXValue is unavailable.
            return charCount <= 0
        }
        return false
    }

    var isTextInputRole: Bool {
        role == (kAXTextAreaRole as String)
            || role == (kAXTextFieldRole as String)
            || role == (kAXComboBoxRole as String)
            || subrole == (kAXSearchFieldSubrole as String)
    }

    var textLength: Int? {
        text?.count ?? charCount
    }

    var lengthDesc: String {
        if let text = text {
            return "len=\(text.count)"
        }
        if let charCount = charCount {
            return "chars=\(charCount)"
        }
        return "available"
    }

    var diagnosticDesc: String {
        let roleDesc = subrole.isEmpty ? (role.isEmpty ? "unknown" : role) : "\(role)/\(subrole)"
        let selDesc: String
        if let range = selectedRange {
            selDesc = "\(range.location)+\(range.length)"
        } else {
            selDesc = "none"
        }
        return "\(lengthDesc), role=\(roleDesc), sel=\(selDesc), settable=\(isRangeSettable)"
    }
}

private func readFocusedTextSnapshot() -> TextSnapshot? {
    guard AXIsProcessTrusted() else { return nil }
    let systemWide = AXUIElementCreateSystemWide()
    var focusedObj: CFTypeRef?
    let focusedErr = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj)
    guard focusedErr == .success, let focusedObj = focusedObj else {
        return nil
    }
    guard CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
        return nil
    }
    let focusedElement = unsafeBitCast(focusedObj, to: AXUIElement.self)

    var pid: pid_t = 0
    if AXUIElementGetPid(focusedElement, &pid) != .success || pid == 0 {
        pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    }

    var valueObj: CFTypeRef?
    let valueErr = AXUIElementCopyAttributeValue(focusedElement, kAXValueAttribute as CFString, &valueObj)
    let text = (valueErr == .success) ? (valueObj as? String) : nil

    var countObj: CFTypeRef?
    let countErr = AXUIElementCopyAttributeValue(focusedElement, kAXNumberOfCharactersAttribute as CFString, &countObj)
    let charCount: Int? = (countErr == .success) ? ((countObj as? Int) ?? (countObj as? NSNumber)?.intValue) : nil

    if text == nil && charCount == nil {
        return nil
    }

    var roleObj: CFTypeRef?
    let role = (AXUIElementCopyAttributeValue(focusedElement, kAXRoleAttribute as CFString, &roleObj) == .success)
        ? (roleObj as? String ?? "")
        : ""

    var subroleObj: CFTypeRef?
    let subrole = (AXUIElementCopyAttributeValue(focusedElement, kAXSubroleAttribute as CFString, &subroleObj) == .success)
        ? (subroleObj as? String ?? "")
        : ""

    var rangeObj: CFTypeRef?
    var selectedRange: CFRange? = nil
    if AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextRangeAttribute as CFString, &rangeObj) == .success,
       let rangeObj = rangeObj,
       CFGetTypeID(rangeObj) == AXValueGetTypeID() {
        let axValue = unsafeBitCast(rangeObj, to: AXValue.self)
        var cfRange = CFRange(location: 0, length: 0)
        if AXValueGetType(axValue) == .cfRange && AXValueGetValue(axValue, .cfRange, &cfRange) {
            selectedRange = cfRange
        }
    }

    var rangeSettable = DarwinBoolean(false)
    let isRangeSettable = AXUIElementIsAttributeSettable(focusedElement, kAXSelectedTextRangeAttribute as CFString, &rangeSettable) == .success && rangeSettable.boolValue

    return TextSnapshot(
        text: text,
        charCount: charCount,
        appPID: pid,
        element: focusedElement,
        role: role,
        subrole: subrole,
        selectedRange: selectedRange,
        isRangeSettable: isRangeSettable
    )
}

private func isLikelyNewlineInsertion(before: TextSnapshot, after: TextSnapshot) -> Bool {
    guard let beforeText = before.text, let afterText = after.text else { return false }
    if afterText == beforeText + "\n" || afterText == beforeText + "\r" || afterText == beforeText + "\r\n" {
        return true
    }
    let newlineCount: (String) -> Int = { str in
        str.unicodeScalars.filter { $0 == "\n" || $0 == "\r" }.count
    }
    return afterText.count == beforeText.count + 1 && newlineCount(afterText) == newlineCount(beforeText) + 1
}

private enum IMEWakeMode: String {
    case none
    case axOnly = "ax-only"
    case arrowOnly = "arrow"
    case spaceBackspace = "space-bs"
}

private let syntheticEventMarker: Int64 = 0x4D41484B // "MAHK"
private let syntheticKeyWindowLock = NSLock()
private var syntheticKeyInFlightCount: Int = 0
private var syntheticKeyIgnoreUntil: CFAbsoluteTime = 0

private func beginSyntheticKeyEvent() {
    syntheticKeyWindowLock.lock()
    syntheticKeyInFlightCount += 1
    syntheticKeyWindowLock.unlock()
}

private func endSyntheticKeyEvent(cooldownSec: Double = 0.15) {
    syntheticKeyWindowLock.lock()
    syntheticKeyInFlightCount = max(0, syntheticKeyInFlightCount - 1)
    syntheticKeyIgnoreUntil = max(syntheticKeyIgnoreUntil, CFAbsoluteTimeGetCurrent() + cooldownSec)
    syntheticKeyWindowLock.unlock()
}

private func isInSyntheticKeyEventWindow() -> Bool {
    syntheticKeyWindowLock.lock()
    let active = syntheticKeyInFlightCount > 0 || CFAbsoluteTimeGetCurrent() < syntheticKeyIgnoreUntil
    syntheticKeyWindowLock.unlock()
    return active
}

private func sendKeyTap(source: CGEventSource, virtualKey: CGKeyCode, holdUs: useconds_t = 15_000) {
    if let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true) {
        down.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        down.post(tap: .cghidEventTap)
    }
    usleep(holdUs)
    if let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) {
        up.flags = []
        up.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        up.post(tap: .cghidEventTap)
    }
}

private func sendModifierTap(_ trigger: VoiceTrigger, synchronous: Bool = false, wakeMode: IMEWakeMode = .none) {
    let work = {
        beginSyntheticKeyEvent()
        defer { endSyntheticKeyEvent() }
        guard canPostSyntheticEvents() else {
            log("ERROR: Synthetic event permission unavailable for \(trigger.rawValue)")
            return
        }
        guard let source = CGEventSource(stateID: .privateState) else {
            log("ERROR: Failed to create CGEventSource for \(trigger.rawValue)")
            return
        }
        if trigger.isModifierKey, CGEventSource.flagsState(.combinedSessionState).contains(trigger.logicalModifierFlag) {
            log("EVENT: Skipping synthetic \(trigger.rawValue) tap because the physical modifier is already held")
            return
        }
        switch wakeMode {
        case .none, .axOnly:
            break
        case .arrowOnly:
            // Fallback wake for non-standard AX roles: harmless Right Arrow + settle window.
            sendKeyTap(source: source, virtualKey: 124, holdUs: 10_000)
            usleep(80_000)
        case .spaceBackspace:
            // On verified empty editable text inputs (e.g. Electron/Chromium right after Return),
            // a real Space + Backspace roundtrip forces Blink/NSTextInputClient to re-activate
            // Doubao's IMKTextInput session before Fn arrives.
            sendKeyTap(source: source, virtualKey: 49, holdUs: 15_000)
            usleep(20_000)
            sendKeyTap(source: source, virtualKey: 51, holdUs: 15_000)
            usleep(80_000)
        }
        if trigger.isModifierKey {
            let currentFlags = CGEventSource.flagsState(.combinedSessionState)
            let downFlags = currentFlags.union(trigger.downFlags)
            if let down = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: true) {
                down.type = .flagsChanged
                down.flags = downFlags
                down.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
                down.post(tap: .cghidEventTap)
            } else {
                log("ERROR: Failed to create keyDown CGEvent for \(trigger.rawValue)")
            }
            usleep(65_000)
            if let up = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: false) {
                up.type = .flagsChanged
                up.flags = CGEventSource.flagsState(.combinedSessionState).subtracting(trigger.downFlags)
                up.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
                up.post(tap: .cghidEventTap)
            } else {
                log("ERROR: Failed to create keyUp CGEvent for \(trigger.rawValue)")
            }
        } else {
            if let down = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: true) {
                down.flags = []
                down.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
                down.post(tap: .cghidEventTap)
            } else {
                log("ERROR: Failed to create keyDown CGEvent for \(trigger.rawValue)")
            }
            usleep(30_000)
            if let up = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: false) {
                up.flags = []
                up.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
                up.post(tap: .cghidEventTap)
            } else {
                log("ERROR: Failed to create keyUp CGEvent for \(trigger.rawValue)")
            }
        }
    }
    if synchronous {
        keyEventQueue.sync(execute: work)
    } else {
        keyEventQueue.async(execute: work)
    }
}

private func sendPasteShortcut(synchronous: Bool = false, isStillValid: (() -> Bool)? = nil) {
    let work = {
        guard isStillValid?() ?? true else {
            log("EVENT: Stale Cmd+V cancelled before dispatch")
            return
        }
        beginSyntheticKeyEvent()
        defer { endSyntheticKeyEvent() }
        guard canPostSyntheticEvents() else {
            log("ERROR: Synthetic event permission unavailable for Cmd+V")
            return
        }
        guard let source = CGEventSource(stateID: .privateState) else {
            log("ERROR: Failed to create CGEventSource for Cmd+V")
            return
        }
        if let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true) {
            down.flags = .maskCommand
            down.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            down.post(tap: .cghidEventTap)
        } else {
            log("ERROR: Failed to create Cmd+V keyDown CGEvent")
        }
        usleep(20_000)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) {
            up.flags = .maskCommand
            up.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            up.post(tap: .cghidEventTap)
        } else {
            log("ERROR: Failed to create Cmd+V keyUp CGEvent")
        }
    }
    if synchronous {
        keyEventQueue.sync(execute: work)
    } else {
        keyEventQueue.async(execute: work)
    }
}

private func readNewClipboardFallbackText(since startChangeCount: Int) -> String? {
    let pb = NSPasteboard.general
    guard pb.changeCount != startChangeCount else { return nil }
    guard let text = pb.string(forType: .string) else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : text
}

private func sendReturnKey(synchronous: Bool = false, isStillValid: (() -> Bool)? = nil) {
    let work = {
        guard isStillValid?() ?? true else {
            log("EVENT: Stale Return cancelled before dispatch")
            return
        }
        guard canPostSyntheticEvents() else {
            log("ERROR: Synthetic event permission unavailable for Return key")
            return
        }
        guard let source = CGEventSource(stateID: .privateState) else {
            log("ERROR: Failed to create CGEventSource for Return key")
            return
        }
        if let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true) {
            down.flags = []
            down.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            down.post(tap: .cghidEventTap)
        } else {
            log("ERROR: Failed to create Return keyDown CGEvent")
        }
        usleep(20_000)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) {
            up.flags = []
            up.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            up.post(tap: .cghidEventTap)
        } else {
            log("ERROR: Failed to create Return keyUp CGEvent")
        }
    }
    if synchronous {
        keyEventQueue.sync(execute: work)
    } else {
        keyEventQueue.async(execute: work)
    }
}

private final class HotkeyController {
    var settleMs: Int = 280
    var maxWaitMs: Int = 4500
    var sessionTimeoutSec: Int = 180
    private let debounceMs: Double = 150

    var triggerSelection: TriggerSelection = {
        if let raw = UserDefaults.standard.string(forKey: triggerSelectionDefaultsKey),
           let saved = TriggerSelection(rawValue: raw) {
            return saved
        }
        return .auto
    }() {
        didSet {
            UserDefaults.standard.set(triggerSelection.rawValue, forKey: triggerSelectionDefaultsKey)
            log("TRIGGER SELECTION CHANGED: \(triggerSelection.rawValue)")
            onStateChanged?()
        }
    }

    private(set) var lastMatchedTrigger: VoiceTrigger = {
        if let raw = UserDefaults.standard.string(forKey: lastMatchedTriggerDefaultsKey),
           let saved = VoiceTrigger(rawValue: raw) {
            return saved
        }
        return .doubaoFn
    }() {
        didSet {
            UserDefaults.standard.set(lastMatchedTrigger.rawValue, forKey: lastMatchedTriggerDefaultsKey)
        }
    }

    var effectiveTrigger: VoiceTrigger {
        if let fixed = triggerSelection.fixedTrigger {
            return fixed
        }
        let detected = detectCurrentInputMethodTrigger()
        if let trigger = detected.trigger {
            if trigger != lastMatchedTrigger {
                lastMatchedTrigger = trigger
                log("IME DETECTED: \(trigger.rawValue) (source=\(detected.sourceID))")
            }
            return trigger
        }
        return lastMatchedTrigger
    }

    var cachedKeyboardTrigger: VoiceTrigger {
        activeTrigger ?? triggerSelection.fixedTrigger ?? lastMatchedTrigger
    }

    var isDeviceConnected: Bool = false {
        didSet { onStateChanged?() }
    }
    var isHIDSeized: Bool = false {
        didSet { onStateChanged?() }
    }
    var isMicAudioActive: Bool = false {
        didSet {
            if oldValue != isMicAudioActive {
                handleMicAudioActiveChanged(isMicAudioActive)
                onStateChanged?()
            }
        }
    }
    var connectedDeviceName: String = "Insta360 Mic Air RX"
    private(set) var isDictating: Bool = false {
        didSet { onStateChanged?() }
    }
    var isMicrophoneInUse: Bool {
        isDictating || isMicAudioActive
    }
    var isAwaitingAutoSend: Bool {
        fallbackWorkItem != nil || pollTimer != nil
    }
    var hasPendingAutoSend: Bool {
        isAwaitingAutoSend || verifyWorkItem != nil
    }
    var onStateChanged: (() -> Void)?

    private var activeTrigger: VoiceTrigger?
    private var lastPressTimestamp: Date = .distantPast
    private var speechStartTime: Date = .distantPast
    private var startSnapshot: TextSnapshot?
    private var startPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var sendGeneration: Int = 0
    private var sawMicAudioActiveDuringDictation: Bool = false
    private var startedWhileMicWasActive: Bool = false
    private var startedByKeyboard: Bool = false
    private var startedFromExternalPressMode: HotkeyMode?
    private var micAudioActiveStartTime: Date?
    private var keyboardConfirmWorkItem: DispatchWorkItem?
    private var micInactiveResetWorkItem: DispatchWorkItem?
    private var timeoutWorkItem: DispatchWorkItem?
    private var fallbackWorkItem: DispatchWorkItem?
    private var verifyWorkItem: DispatchWorkItem?
    private var pollTimer: DispatchSourceTimer?
    private var clipboardOnlyTimer: DispatchSourceTimer?

    private func clearDictationTrackingState() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        micInactiveResetWorkItem?.cancel()
        micInactiveResetWorkItem = nil
        keyboardConfirmWorkItem?.cancel()
        keyboardConfirmWorkItem = nil
        sawMicAudioActiveDuringDictation = false
        startedWhileMicWasActive = false
        startedByKeyboard = false
        startedFromExternalPressMode = nil
        activeTrigger = nil
        isDictating = false
    }

    func refreshDetectedInputMethod(logAlways: Bool = false) {
        let detected = detectCurrentInputMethodTrigger()
        if let trigger = detected.trigger {
            let changed = trigger != lastMatchedTrigger
            if changed {
                lastMatchedTrigger = trigger
            }
            if changed || logAlways {
                log("IME DETECTED: \(trigger.rawValue) (source=\(detected.sourceID))")
            }
            if triggerSelection == .auto, isDictating, let active = activeTrigger, trigger != active {
                clearDictationTrackingState()
                cancelPendingAutoSend()
                log("STATE: Input method switched during dictation -> reset to idle")
            }
        } else if logAlways {
            log("IME INFO: Non-voice input source active (source=\(detected.sourceID)), fallback=\(lastMatchedTrigger.rawValue)")
        }
        onStateChanged?()
    }

    private func handleMicAudioActiveChanged(_ active: Bool) {
        if active {
            if micAudioActiveStartTime == nil {
                micAudioActiveStartTime = Date()
            }
            micInactiveResetWorkItem?.cancel()
            micInactiveResetWorkItem = nil
            keyboardConfirmWorkItem?.cancel()
            keyboardConfirmWorkItem = nil
            if isDictating {
                sawMicAudioActiveDuringDictation = true
            }
            return
        }
        let activeStartedAt = micAudioActiveStartTime
        micAudioActiveStartTime = nil
        guard isDictating, sawMicAudioActiveDuringDictation else { return }
        let stopTime = Date()
        let elapsedSinceStart = stopTime.timeIntervalSince(speechStartTime)
        if startedWhileMicWasActive,
           let externalPressMode = startedFromExternalPressMode,
           elapsedSinceStart <= 1.5 {
            let pressBaseline = startSnapshot
            let pressPBCount = startPasteboardChangeCount
            let stopTrigger = activeTrigger ?? effectiveTrigger
            let externalSpeechSec = activeStartedAt.map { max(1.0, stopTime.timeIntervalSince($0)) } ?? max(1.0, elapsedSinceStart)
            let stopFrontAppPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let stopSnapshot = readFocusedTextSnapshot()
            clearDictationTrackingState()
            cancelPendingAutoSend()
            if externalPressMode == .toggleAndSend {
                log("EVENT: Mic stopped \(Int(elapsedSinceStart * 1000))ms after press while mic was already active -> treating as stop of external dictation (speech=\(String(format: "%.1f", externalSpeechSec))s, ax=\(stopSnapshot?.lengthDesc ?? "unavailable"))")
                startAutoSendWatcher(
                    stopTime: stopTime,
                    speechSec: externalSpeechSec,
                    stopFrontAppPID: stopFrontAppPID,
                    stopSnapshot: stopSnapshot,
                    baselineSnapshot: pressBaseline,
                    treatExistingTextAsReady: true,
                    trigger: stopTrigger,
                    startPasteboardChangeCount: pressPBCount
                )
            } else {
                log("EVENT: Mic stopped \(Int(elapsedSinceStart * 1000))ms after press while mic was already active (toggle-only) -> reset to idle")
            }
            return
        }
        micInactiveResetWorkItem?.cancel()
        let capturedTrigger = activeTrigger
        let capturedStartSnap = startSnapshot
        let capturedPBCount = startPasteboardChangeCount
        let capturedGeneration = sendGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.sendGeneration == capturedGeneration else { return }
            self.micInactiveResetWorkItem = nil
            guard self.isDictating, !self.isMicAudioActive else { return }
            if capturedTrigger == .doubaoFn,
               let baseline = capturedStartSnap,
               baseline.isTextInputRole,
               let currentSnap = readFocusedTextSnapshot(),
               currentSnap.isSameFocus(as: baseline),
               currentSnap == baseline,
               let pastedText = readNewClipboardFallbackText(since: capturedPBCount) {
                AXUIElementSetAttributeValue(currentSnap.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                log("EVENT: Doubao clipboard fallback detected on external mic stop (pb-len=\(pastedText.count)) -> sending Cmd+V (no auto-return)")
                sendPasteShortcut(isStillValid: { [weak self] in self?.sendGeneration == capturedGeneration })
            }
            self.resetDictationState(reason: "mic audio stopped externally")
        }
        micInactiveResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1500), execute: item)
    }

    private func cancelPendingAutoSend(reason: String? = nil) {
        let hadPending = hasPendingAutoSend
        sendGeneration += 1
        fallbackWorkItem?.cancel()
        fallbackWorkItem = nil
        verifyWorkItem?.cancel()
        verifyWorkItem = nil
        pollTimer?.cancel()
        pollTimer = nil
        clipboardOnlyTimer?.cancel()
        clipboardOnlyTimer = nil
        if hadPending, let reason = reason {
            log("EVENT: Pending auto-send cancelled (\(reason))")
        }
    }

    func resetDictationState(reason: String = "manual") {
        clearDictationTrackingState()
        cancelPendingAutoSend()
        log("STATE: Dictation state reset to idle (\(reason))")
    }

    private func scheduleSessionTimeout() {
        timeoutWorkItem?.cancel()
        let timeoutSec = sessionTimeoutSec
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isDictating else { return }
            self.clearDictationTrackingState()
            log("STATE: Dictation session timed out (\(timeoutSec)s) -> reset to idle")
        }
        timeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeoutSec), execute: item)
    }

    func handleKeyboardTriggerTap(_ trigger: VoiceTrigger, pressedAt: Date) {
        let expected = activeTrigger ?? effectiveTrigger
        guard trigger == expected else { return }

        let now = Date()
        if !isDictating {
            cancelPendingAutoSend(reason: "keyboard trigger tap (\(trigger.rawValue))")
            activeTrigger = trigger
            isDictating = true
            speechStartTime = pressedAt
            micInactiveResetWorkItem?.cancel()
            micInactiveResetWorkItem = nil
            keyboardConfirmWorkItem?.cancel()
            keyboardConfirmWorkItem = nil
            startedByKeyboard = true
            sawMicAudioActiveDuringDictation = isMicAudioActive
            startedWhileMicWasActive = isMicAudioActive
            startedFromExternalPressMode = nil
            startSnapshot = readFocusedTextSnapshot()
            startPasteboardChangeCount = NSPasteboard.general.changeCount
            let frontAppName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
            log("EVENT: Keyboard start detected (trigger=\(trigger.rawValue), app=\(frontAppName), mic-active=\(isMicAudioActive), ax=\(startSnapshot?.diagnosticDesc ?? "unavailable"))")
            scheduleSessionTimeout()
            if !isMicAudioActive {
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.keyboardConfirmWorkItem = nil
                    guard self.isDictating,
                          self.startedByKeyboard,
                          !self.sawMicAudioActiveDuringDictation,
                          !self.isMicAudioActive else { return }
                    self.resetDictationState(reason: "keyboard trigger did not activate mic")
                }
                keyboardConfirmWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(2000), execute: item)
            }
        } else {
            let speechSec = max(0.0, now.timeIntervalSince(speechStartTime))
            log("EVENT: Keyboard stop detected (trigger=\(trigger.rawValue), speech=\(String(format: "%.1f", speechSec))s) -> reset to idle")
            resetDictationState(reason: "stopped by keyboard trigger")
        }
    }

    private func sendReturnWithVerify(snapshotAtSend: TextSnapshot?) {
        let expectedGen = sendGeneration
        let stillValid = { [weak self] in self?.sendGeneration == expectedGen }
        sendReturnKey(isStillValid: stillValid)
        guard let beforeSend = snapshotAtSend else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.verifyWorkItem = nil
            guard !self.isDictating, self.sendGeneration == expectedGen else { return }
            if beforeSend.appPID != 0,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != beforeSend.appPID {
                log("EVENT: Focus changed after Return -> skip retry")
                return
            }
            guard let current = readFocusedTextSnapshot() else { return }
            guard current.isSameFocus(as: beforeSend) else {
                log("EVENT: Focus changed after Return -> skip retry")
                return
            }
            if isLikelyNewlineInsertion(before: beforeSend, after: current) {
                log("EVENT: Return inserted newline -> skip retry")
                return
            }
            if current.isEmptyTextInput {
                log("EVENT: Input cleared after Return (\(beforeSend.lengthDesc) -> \(current.lengthDesc)) -> skip retry")
                return
            }
            if current != beforeSend {
                if let beforeLen = beforeSend.textLength,
                   let currentLen = current.textLength,
                   beforeLen > 0,
                   currentLen * 2 <= beforeLen {
                    log("EVENT: Text substantially shortened after Return (\(beforeSend.lengthDesc) -> \(current.lengthDesc)) -> skip retry")
                    return
                }
                log("EVENT: Text updated during Return (\(beforeSend.lengthDesc) -> \(current.lengthDesc)) -> retrying Return once")
                sendReturnKey(isStillValid: stillValid)
            } else {
                log("EVENT: Text unchanged after Return (\(current.lengthDesc)) -> retrying Return once")
                sendReturnKey(isStillValid: stillValid)
            }
        }
        verifyWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400), execute: item)
    }

    func handleVoicePress(from source: PressSource) {
        let mode = source.mode()
        let sourceName = source == .mic ? "mic" : "mouse"
        let now = Date()
        let elapsedMs = now.timeIntervalSince(lastPressTimestamp) * 1000.0
        if elapsedMs < debounceMs {
            log("EVENT: Press ignored by debounce (source=\(sourceName), elapsed=\(Int(elapsedMs))ms < \(Int(debounceMs))ms)")
            return
        }
        lastPressTimestamp = now

        if isDictating,
           startedByKeyboard,
           !sawMicAudioActiveDuringDictation,
           !isMicAudioActive {
            let elapsedSinceKey = now.timeIntervalSince(speechStartTime)
            let currentSnap = readFocusedTextSnapshot()
            let focusChanged: Bool = {
                guard let start = startSnapshot, let current = currentSnap else {
                    return startSnapshot == nil && currentSnap != nil
                }
                return !current.isSameFocus(as: start)
            }()
            let textUnchanged = (currentSnap == startSnapshot)
            if focusChanged || (elapsedSinceKey >= 0.7 && textUnchanged) {
                log("STATE: Unconfirmed keyboard start expired on \(sourceName) press (elapsed=\(Int(elapsedSinceKey * 1000))ms, focusChanged=\(focusChanged)) -> treating press as start")
                resetDictationState(reason: "unconfirmed keyboard trigger")
            }
        }

        if !isDictating {
            if isAwaitingAutoSend && mode == .toggleAndSend {
                let snap = readFocusedTextSnapshot()
                if snap?.isEmptyTextInput == true {
                    cancelPendingAutoSend(reason: "new press on empty input from \(sourceName)")
                } else {
                    cancelPendingAutoSend()
                    log("EVENT: Press while awaiting auto-send (source=\(sourceName)) -> sending Return immediately (ax=\(snap?.lengthDesc ?? "unavailable"))")
                    sendReturnWithVerify(snapshotAtSend: snap)
                    return
                }
            } else {
                cancelPendingAutoSend(reason: "new press from \(sourceName)")
            }
            if source == .mic {
                micMonitor.ensureMicAirDefaultInputIfEnabled()
            }
            let trigger = effectiveTrigger
            activeTrigger = trigger
            isDictating = true
            speechStartTime = now
            micInactiveResetWorkItem?.cancel()
            micInactiveResetWorkItem = nil
            keyboardConfirmWorkItem?.cancel()
            keyboardConfirmWorkItem = nil
            startedByKeyboard = false
            sawMicAudioActiveDuringDictation = isMicAudioActive
            startedWhileMicWasActive = isMicAudioActive
            startedFromExternalPressMode = mode
            startSnapshot = readFocusedTextSnapshot()
            startPasteboardChangeCount = NSPasteboard.general.changeCount
            let frontAppName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
            let currentTIS = detectCurrentInputMethodTrigger().sourceID
            let tisDesc = currentTIS.isEmpty ? "unknown" : currentTIS
            var wakeMode: IMEWakeMode = .none
            if !isMicAudioActive, trigger == .doubaoFn, let snap = startSnapshot {
                AXUIElementSetAttributeValue(snap.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if snap.isEmptyTextInput {
                    if snap.isRangeSettable {
                        var zeroRange = CFRange(location: 0, length: 0)
                        if let rangeVal = AXValueCreate(.cfRange, &zeroRange) {
                            AXUIElementSetAttributeValue(snap.element, kAXSelectedTextRangeAttribute as CFString, rangeVal)
                        }
                    }
                    wakeMode = snap.isTextInputRole ? .spaceBackspace : .arrowOnly
                } else if snap.isTextInputRole {
                    if snap.isRangeSettable, var curRange = snap.selectedRange,
                       let rangeVal = AXValueCreate(.cfRange, &curRange) {
                        AXUIElementSetAttributeValue(snap.element, kAXSelectedTextRangeAttribute as CFString, rangeVal)
                    }
                    if let curRange = snap.selectedRange, curRange.length == 0 {
                        wakeMode = .spaceBackspace
                    } else {
                        wakeMode = .axOnly
                    }
                }
            }
            log("EVENT: Start dictation (source=\(sourceName), mode=\(mode.rawValue), trigger=\(trigger.rawValue), app=\(frontAppName), tis=\(tisDesc), wake=\(wakeMode.rawValue)) -> sending tap (ax: \(startSnapshot?.diagnosticDesc ?? "unavailable"))")
            sendModifierTap(trigger, wakeMode: wakeMode)
            scheduleSessionTimeout()
        } else {
            let trigger = activeTrigger ?? effectiveTrigger
            let wasStartedByKeyboard = startedByKeyboard
            let stopPBCount = NSPasteboard.general.changeCount
            clearDictationTrackingState()
            cancelPendingAutoSend()

            let stopTime = Date()
            let speechSec = max(0.0, stopTime.timeIntervalSince(speechStartTime))
            let originDesc = wasStartedByKeyboard ? ", origin=keyboard" : ""

            if mode == .toggleOnly {
                let stopSnapshot = readFocusedTextSnapshot()
                log("EVENT: Stop dictation (source=\(sourceName), toggle-only, trigger=\(trigger.rawValue)\(originDesc), speech=\(String(format: "%.1f", speechSec))s) -> sending tap")
                sendModifierTap(trigger)
                if trigger == .doubaoFn,
                   let snap = stopSnapshot,
                   snap.isTextInputRole,
                   snap == startSnapshot {
                    startClipboardPasteOnlyWatcher(
                        stopTime: stopTime,
                        stopSnapshot: snap,
                        startPasteboardChangeCount: stopPBCount
                    )
                }
                return
            }

            let stopFrontAppPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let stopSnapshot = readFocusedTextSnapshot()
            log("EVENT: Stop dictation (source=\(sourceName), trigger=\(trigger.rawValue)\(originDesc)) -> sending tap (speech=\(String(format: "%.1f", speechSec))s, ax=\(stopSnapshot?.lengthDesc ?? "unavailable"))")
            sendModifierTap(trigger)
            startAutoSendWatcher(
                stopTime: stopTime,
                speechSec: speechSec,
                stopFrontAppPID: stopFrontAppPID,
                stopSnapshot: stopSnapshot,
                baselineSnapshot: startSnapshot,
                treatExistingTextAsReady: false,
                trigger: trigger,
                startPasteboardChangeCount: stopPBCount
            )
        }
    }

    private func startClipboardPasteOnlyWatcher(
        stopTime: Date,
        stopSnapshot: TextSnapshot,
        startPasteboardChangeCount: Int
    ) {
        clipboardOnlyTimer?.cancel()
        let watcherGeneration = sendGeneration
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.sendGeneration == watcherGeneration else { return }
            let elapsedMs = Int(Date().timeIntervalSince(stopTime) * 1000.0)
            if elapsedMs > 2200 {
                self.clipboardOnlyTimer?.cancel()
                self.clipboardOnlyTimer = nil
                return
            }
            if stopSnapshot.appPID != 0,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != stopSnapshot.appPID {
                self.clipboardOnlyTimer?.cancel()
                self.clipboardOnlyTimer = nil
                log("EVENT: Frontmost app changed during clipboard fallback -> cancel paste")
                return
            }
            guard let current = readFocusedTextSnapshot() else {
                self.clipboardOnlyTimer?.cancel()
                self.clipboardOnlyTimer = nil
                log("EVENT: AX focus unavailable during clipboard fallback -> cancel paste")
                return
            }
            guard current.isSameFocus(as: stopSnapshot), current == stopSnapshot else {
                self.clipboardOnlyTimer?.cancel()
                self.clipboardOnlyTimer = nil
                log("EVENT: Focused element changed during clipboard fallback -> cancel paste")
                return
            }
            if elapsedMs >= 350,
               let pastedText = readNewClipboardFallbackText(since: startPasteboardChangeCount) {
                self.clipboardOnlyTimer?.cancel()
                self.clipboardOnlyTimer = nil
                AXUIElementSetAttributeValue(stopSnapshot.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                log("EVENT: Doubao clipboard fallback detected (toggle-only, pb-len=\(pastedText.count), delay=\(elapsedMs)ms) -> sending Cmd+V")
                sendPasteShortcut(isStillValid: { [weak self] in self?.sendGeneration == watcherGeneration })
            }
        }
        clipboardOnlyTimer = timer
        timer.resume()
    }

    private func startAutoSendWatcher(
        stopTime: Date,
        speechSec: Double,
        stopFrontAppPID: pid_t,
        stopSnapshot: TextSnapshot?,
        baselineSnapshot: TextSnapshot?,
        treatExistingTextAsReady: Bool,
        trigger: VoiceTrigger,
        startPasteboardChangeCount: Int
    ) {
        let watcherGeneration = sendGeneration
        guard let initialStopSnap = stopSnapshot else {
            let dynamicFallbackMs: Int
            if speechSec < 3.0 {
                dynamicFallbackMs = 1000
            } else if speechSec < 8.0 {
                dynamicFallbackMs = 1800
            } else {
                dynamicFallbackMs = 2400
            }
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, self.sendGeneration == watcherGeneration else { return }
                self.fallbackWorkItem = nil
                if stopFrontAppPID != 0,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier != stopFrontAppPID {
                    log("EVENT: Frontmost app changed during fallback -> cancel auto-send")
                    return
                }
                if let current = readFocusedTextSnapshot() {
                    guard current.isTextInputRole,
                          !current.isEmptyTextInput,
                          (stopFrontAppPID == 0 || current.appPID == stopFrontAppPID) else {
                        log("EVENT: AX snapshot invalid or empty during fallback -> skip auto-send")
                        return
                    }
                    if let baselineSnapshot = baselineSnapshot {
                        guard current.isSameFocus(as: baselineSnapshot) else {
                            log("EVENT: Focus changed during AX fallback -> cancel auto-send")
                            return
                        }
                        guard treatExistingTextAsReady || current != baselineSnapshot else {
                            log("EVENT: No confirmed text change during AX fallback -> skip auto-send")
                            return
                        }
                    }
                    log("EVENT: Auto-send (fallback with verified AX focus, delay=\(dynamicFallbackMs)ms) -> sending Return")
                    self.sendReturnWithVerify(snapshotAtSend: current)
                } else if baselineSnapshot != nil {
                    log("EVENT: AX focus disappeared during fallback -> skip auto-send")
                    return
                } else {
                    log("EVENT: Auto-send (fallback, ax unavailable, delay=\(dynamicFallbackMs)ms) -> sending Return")
                    sendReturnKey(isStillValid: { [weak self] in self?.sendGeneration == watcherGeneration })
                }
            }
            fallbackWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(dynamicFallbackMs), execute: item)
            return
        }

        let baselineMatchesStop = baselineSnapshot.map { initialStopSnap.isSameFocus(as: $0) } ?? false
        let alreadyUpdatedBeforeStop = baselineMatchesStop
            && !initialStopSnap.isEmptyTextInput
            && (treatExistingTextAsReady || initialStopSnap != baselineSnapshot)
        let axFallbackMs = alreadyUpdatedBeforeStop
            ? min(maxWaitMs, 900)
            : min(maxWaitMs, max(1800, Int(speechSec * 350.0) + 1200))
        let settleThresholdMs = settleMs
        let startSnapAtStart = baselineMatchesStop ? baselineSnapshot : nil
        var lastObservedSnapshot = initialStopSnap
        var lastChangeTime = stopTime
        var sawPostStopChange = false
        var didApplyClipboardFallback = false
        var clipboardFallbackAtMs: Int = 0
        var focusUnavailableTicks = 0

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.sendGeneration == watcherGeneration else { return }
            let tickNow = Date()
            let elapsedSinceStopMs = Int(tickNow.timeIntervalSince(stopTime) * 1000.0)

            if initialStopSnap.appPID != 0,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != initialStopSnap.appPID {
                self.cancelPendingAutoSend(reason: "frontmost app changed while waiting")
                log("EVENT: Frontmost app changed while waiting -> cancel auto-send")
                return
            }

            if let current = readFocusedTextSnapshot() {
                focusUnavailableTicks = 0
                if !current.isSameFocus(as: initialStopSnap) {
                    self.cancelPendingAutoSend(reason: "focused element changed while waiting")
                    log("EVENT: Focused element changed while waiting -> cancel auto-send")
                    return
                }
                let selectionChanged = !sameCFRange(current.selectedRange, lastObservedSnapshot.selectedRange)
                if current != lastObservedSnapshot {
                    lastObservedSnapshot = current
                    lastChangeTime = tickNow
                    sawPostStopChange = true
                    log("AX: Text updated (\(current.lengthDesc))")
                } else if selectionChanged {
                    // Only cancel on an explicit caret jump while idle (both ranges empty
                    // and no post-stop text update yet), so IME composition commit/caret
                    // finalization never falsely cancels auto-send.
                    let wasCaret = (lastObservedSnapshot.selectedRange?.length ?? 0) == 0
                    let isCaret = (current.selectedRange?.length ?? 0) == 0
                    if !sawPostStopChange && wasCaret && isCaret {
                        self.cancelPendingAutoSend(reason: "selection changed while waiting")
                        log("EVENT: Selection changed while waiting -> cancel auto-send")
                        return
                    }
                    lastObservedSnapshot = current
                }
            } else {
                focusUnavailableTicks += 1
                if focusUnavailableTicks >= 3 {
                    self.cancelPendingAutoSend(reason: "AX focus unavailable while waiting")
                    log("EVENT: AX focus unavailable for \(focusUnavailableTicks) ticks -> cancel auto-send")
                    return
                }
            }

            if trigger == .doubaoFn,
               !didApplyClipboardFallback,
               !sawPostStopChange,
               !alreadyUpdatedBeforeStop,
               elapsedSinceStopMs >= 350,
               initialStopSnap.isTextInputRole,
               let pastedText = readNewClipboardFallbackText(since: startPasteboardChangeCount) {
                didApplyClipboardFallback = true
                clipboardFallbackAtMs = elapsedSinceStopMs
                AXUIElementSetAttributeValue(initialStopSnap.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                log("EVENT: Doubao clipboard fallback detected (pb-len=\(pastedText.count), delay=\(elapsedSinceStopMs)ms) -> sending Cmd+V")
                sendPasteShortcut(isStillValid: { [weak self] in self?.sendGeneration == watcherGeneration })
            }

            let settledMs = Int(tickNow.timeIntervalSince(lastChangeTime) * 1000.0)
            let baselineLen = startSnapAtStart?.textLength ?? initialStopSnap.textLength ?? 0
            let currentLen = lastObservedSnapshot.textLength ?? 0
            let addedChars = max(0, currentLen - baselineLen)
            let effectiveSettleMs: Int
            if speechSec >= 5.0 && addedChars <= 8 && elapsedSinceStopMs < 2500 {
                effectiveSettleMs = max(settleThresholdMs, 800)
            } else {
                effectiveSettleMs = settleThresholdMs
            }
            var fallbackDeadlineMs = sawPostStopChange ? maxWaitMs : axFallbackMs
            if didApplyClipboardFallback && !sawPostStopChange {
                fallbackDeadlineMs = min(maxWaitMs, max(fallbackDeadlineMs, clipboardFallbackAtMs + 1200))
            }
            if sawPostStopChange && settledMs >= effectiveSettleMs {
                let snapshotAtSend = lastObservedSnapshot
                guard !snapshotAtSend.isEmptyTextInput else {
                    self.cancelPendingAutoSend(reason: "empty text after settle")
                    log("EVENT: Settled snapshot is empty -> skip auto-send")
                    return
                }
                self.cancelPendingAutoSend(reason: "text settled")
                log("EVENT: Text settled (\(effectiveSettleMs)ms after update) -> sending Return")
                self.sendReturnWithVerify(snapshotAtSend: snapshotAtSend)
            } else if elapsedSinceStopMs >= fallbackDeadlineMs {
                self.cancelPendingAutoSend(reason: "auto-send deadline reached")
                if !sawPostStopChange && !alreadyUpdatedBeforeStop {
                    log("EVENT: No confirmed post-stop text update -> skip auto-send")
                    return
                }
                let snapshotAtSend = lastObservedSnapshot
                guard !snapshotAtSend.isEmptyTextInput else {
                    log("EVENT: Fallback snapshot is empty -> skip auto-send")
                    return
                }
                log("EVENT: Auto-send (ax fallback after \(fallbackDeadlineMs)ms) -> sending Return")
                self.sendReturnWithVerify(snapshotAtSend: snapshotAtSend)
            }
        }
        pollTimer = timer
        timer.resume()
    }

}

private let controller = HotkeyController()

private let mouseButtonKey = "MicAirHotkeyMouseButton"
private var mouseButton: Int = {
    let defaults = UserDefaults.standard
    let raw = defaults.object(forKey: mouseButtonKey) as? Int ?? 4
    let normalized = normalizedMouseButton(raw)
    if raw != normalized {
        defaults.set(normalized, forKey: mouseButtonKey)
        log("CONFIG: Invalid mouse button \(raw) normalized to \(normalized)")
    }
    return normalized
}()
private var mouseTap: CFMachPort?
private var mouseTapSource: CFRunLoopSource?
private var capturedButton: Int?

private func configureMouseTap() {
    if let source = mouseTapSource {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        mouseTapSource = nil
    }
    if let tap = mouseTap {
        CFMachPortInvalidate(tap)
        mouseTap = nil
        capturedButton = nil
    }
    guard [3, 4].contains(mouseButton), AXIsProcessTrusted() else { return }
    let mask = [CGEventType.otherMouseDown, .otherMouseUp, .otherMouseDragged]
        .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
        options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                capturedButton = nil
                if let tap = mouseTap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            let number = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            guard number == mouseButton else { return Unmanaged.passUnretained(event) }
            if type == .otherMouseDown {
                capturedButton = number
                DispatchQueue.main.async {
                    log("MOUSE: button \(number) pressed")
                    controller.handleVoicePress(from: .mouse)
                }
                return nil
            }
            guard capturedButton == number else { return Unmanaged.passUnretained(event) }
            if type == .otherMouseUp { capturedButton = nil }
            return nil
        }, userInfo: nil) else {
        log("MOUSE: failed to install event tap")
        return
    }
    mouseTap = tap
    if let source = CFMachPortCreateRunLoopSource(nil, tap, 0) {
        mouseTapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
    CGEvent.tapEnable(tap: tap, enable: true)
    log("MOUSE: listening for button \(mouseButton)")
}

private let significantModifierFlags: CGEventFlags = [
    .maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn
]
private let maxKeyboardSoloTapSec: TimeInterval = 0.45
private var keyboardTap: CFMachPort?
private var keyboardTapSource: CFRunLoopSource?
private var pendingModifierTrigger: VoiceTrigger?
private var pendingModifierKeyCode: CGKeyCode = 0
private var pendingModifierDownTime: Date = .distantPast
private var pendingModifierInvalidated: Bool = false

private func resetPendingKeyboardTrigger() {
    pendingModifierTrigger = nil
    pendingModifierKeyCode = 0
    pendingModifierDownTime = .distantPast
    pendingModifierInvalidated = false
}

private func configureKeyboardTap() {
    if let source = keyboardTapSource {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        keyboardTapSource = nil
    }
    if let tap = keyboardTap {
        CFMachPortInvalidate(tap)
        keyboardTap = nil
    }
    resetPendingKeyboardTrigger()

    let canListen = AXIsProcessTrusted() || IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    guard canListen else { return }

    let mask = [
        CGEventType.flagsChanged,
        .keyDown,
        .leftMouseDown,
        .rightMouseDown,
        .otherMouseDown,
        .scrollWheel
    ].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }

    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .tailAppendEventTap,
        options: .listenOnly,
        eventsOfInterest: mask,
        callback: { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                resetPendingKeyboardTrigger()
                if let tap = keyboardTap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }

            if event.getIntegerValueField(.eventSourceUserData) == syntheticEventMarker
                || isInSyntheticKeyEventWindow() {
                return Unmanaged.passUnretained(event)
            }

            switch type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
                if pendingModifierTrigger != nil {
                    pendingModifierInvalidated = true
                }
            case .keyDown:
                if pendingModifierTrigger != nil {
                    pendingModifierInvalidated = true
                    return Unmanaged.passUnretained(event)
                }
                guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else {
                    return Unmanaged.passUnretained(event)
                }
                let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
                let watchedTrigger = controller.cachedKeyboardTrigger
                if !watchedTrigger.isModifierKey && watchedTrigger.matchesPhysicalKeyCode(keyCode) {
                    let activeMods = event.flags.intersection(significantModifierFlags)
                    if activeMods.subtracting(.maskSecondaryFn).isEmpty {
                        let pressedAt = Date()
                        DispatchQueue.main.async {
                            controller.handleKeyboardTriggerTap(watchedTrigger, pressedAt: pressedAt)
                        }
                    }
                }
            case .flagsChanged:
                let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
                let activeMods = event.flags.intersection(significantModifierFlags)

                if let pending = pendingModifierTrigger {
                    if keyCode == pendingModifierKeyCode {
                        let isStillDown = activeMods.contains(pending.logicalModifierFlag)
                        if !isStillDown {
                            let downTime = pendingModifierDownTime
                            let wasValid = !pendingModifierInvalidated && activeMods.isEmpty
                            resetPendingKeyboardTrigger()
                            let holdSec = Date().timeIntervalSince(downTime)
                            if wasValid && holdSec <= maxKeyboardSoloTapSec {
                                DispatchQueue.main.async {
                                    controller.handleKeyboardTriggerTap(pending, pressedAt: downTime)
                                }
                            }
                        } else if activeMods != pending.logicalModifierFlag {
                            pendingModifierInvalidated = true
                        }
                    } else {
                        pendingModifierInvalidated = true
                    }
                    return Unmanaged.passUnretained(event)
                }

                let watchedTrigger = controller.cachedKeyboardTrigger
                if watchedTrigger.isModifierKey,
                   watchedTrigger.matchesPhysicalKeyCode(keyCode),
                   activeMods == watchedTrigger.logicalModifierFlag {
                    pendingModifierTrigger = watchedTrigger
                    pendingModifierKeyCode = keyCode
                    pendingModifierDownTime = Date()
                    pendingModifierInvalidated = false
                }
            default:
                break
            }

            return Unmanaged.passUnretained(event)
        },
        userInfo: nil
    ) else {
        log("KEYBOARD: failed to install passive event tap")
        return
    }
    keyboardTap = tap
    if let source = CFMachPortCreateRunLoopSource(nil, tap, 0) {
        keyboardTapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
    CGEvent.tapEnable(tap: tap, enable: true)
    log("KEYBOARD: passive trigger listener active")
}

private var hidManager: IOHIDManager?
private var matchedHIDDevices = Set<UInt>()
private var permissionTimer: DispatchSourceTimer?
private var hidRetryTimer: DispatchSourceTimer?

private func hidDeviceToken(_ device: IOHIDDevice) -> UInt {
    UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
}

private func deviceName(_ device: IOHIDDevice) -> String {
    if let prop = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String {
        return prop
    }
    return "Insta360 Mic Air RX"
}

private let onDeviceMatched: IOHIDDeviceCallback = { _, _, _, device in
    let name = deviceName(device)
    let token = hidDeviceToken(device)
    matchedHIDDevices.insert(token)
    controller.connectedDeviceName = name
    controller.isDeviceConnected = !matchedHIDDevices.isEmpty
    log("DEVICE CONNECTED: \(name) (matched=\(matchedHIDDevices.count), VID=0x\(String(targetVendorID, radix: 16)), PID=0x\(String(targetProductID, radix: 16)))")
}

private let onDeviceRemoved: IOHIDDeviceCallback = { _, _, _, device in
    let name = deviceName(device)
    matchedHIDDevices.remove(hidDeviceToken(device))
    controller.isDeviceConnected = !matchedHIDDevices.isEmpty
    log("DEVICE DISCONNECTED: \(name) (remaining=\(matchedHIDDevices.count))")
    if matchedHIDDevices.isEmpty, controller.isDictating || controller.hasPendingAutoSend {
        controller.resetDictationState(reason: "device disconnected")
    }
}

private let onInputValue: IOHIDValueCallback = { _, _, _, value in
    let element = IOHIDValueGetElement(value)
    let usagePage = IOHIDElementGetUsagePage(element)
    let usage = IOHIDElementGetUsage(element)
    let intValue = IOHIDValueGetIntegerValue(value)

    if usagePage == usagePageConsumer && usage == usageVolumeIncrement && intValue == 1 {
        controller.handleVoicePress(from: .mic)
    }
}

private func expectedLaunchAgentPlist() -> [String: Any] {
    let executable = Bundle.main.executablePath ?? Bundle.main.bundlePath
    return [
        "Label": launchAgentLabel,
        "ProgramArguments": [executable],
        "RunAtLoad": true,
        // 仅异常退出（崩溃）时自动拉起；菜单「退出」与单实例退出均为 exit(0)，不会被重启
        "KeepAlive": ["SuccessfulExit": false],
        "ProcessType": "Interactive",
        "ThrottleInterval": 10
    ]
}

private func isLaunchAtLoginEnabled() -> Bool {
    FileManager.default.fileExists(atPath: launchAgentPath)
}

private func writeLaunchAgentPlist() -> Bool {
    guard let data = try? PropertyListSerialization.data(fromPropertyList: expectedLaunchAgentPlist(), format: .xml, options: 0) else {
        log("ERROR: Failed to serialize LaunchAgent plist")
        return false
    }
    do {
        try data.write(to: URL(fileURLWithPath: launchAgentPath), options: .atomic)
        return true
    } catch {
        log("ERROR: Failed to write LaunchAgent plist: \(error.localizedDescription)")
        return false
    }
}

private func syncLaunchAtLoginPathIfNeeded() {
    guard FileManager.default.fileExists(atPath: launchAgentPath),
          let data = FileManager.default.contents(atPath: launchAgentPath),
          let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
        return
    }
    guard !(obj as NSDictionary).isEqual(to: expectedLaunchAgentPlist()) else { return }
    if writeLaunchAgentPlist() {
        log("LAUNCH AT LOGIN: plist updated (\(Bundle.main.bundlePath))")
    }
}

private func setLaunchAtLoginEnabled(_ enabled: Bool) {
    if !enabled {
        try? FileManager.default.removeItem(atPath: launchAgentPath)
        log("LAUNCH AT LOGIN: disabled")
        return
    }
    let dir = (launchAgentPath as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if writeLaunchAgentPlist() {
        log("LAUNCH AT LOGIN: enabled (\(Bundle.main.bundlePath))")
    }
}

private func startAccessibilityMonitorIfNeeded() {
    let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    let axTrusted = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
    if axTrusted {
        log("PERMISSION: Accessibility (AXIsProcessTrusted) = true")
        controller.onStateChanged?()
        return
    }
    log("PERMISSION WARN: Accessibility (AXIsProcessTrusted) = false. 请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 MicAirHotkey。")
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
    timer.setEventHandler {
        if AXIsProcessTrusted() {
            log("PERMISSION GRANTED: Accessibility (AXIsProcessTrusted) = true")
            configureMouseTap()
            configureKeyboardTap()
            permissionTimer?.cancel()
            permissionTimer = nil
            controller.onStateChanged?()
        }
    }
    permissionTimer = timer
    timer.resume()
}

private func setupHIDManager() {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    hidManager = manager
    let matching: [String: Any] = [
        kIOHIDVendorIDKey as String: targetVendorID,
        kIOHIDProductIDKey as String: targetProductID
    ]
    IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
    IOHIDManagerRegisterDeviceMatchingCallback(manager, onDeviceMatched, nil)
    IOHIDManagerRegisterDeviceRemovalCallback(manager, onDeviceRemoved, nil)
    IOHIDManagerRegisterInputValueCallback(manager, onInputValue, nil)
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

    let seizeRet = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
    if seizeRet == kIOReturnSuccess {
        controller.isHIDSeized = true
        hidRetryTimer?.cancel()
        hidRetryTimer = nil
        log("HID OPEN: kIOReturnSuccess (exclusive seize mode active - volume increment intercepted)")
    } else {
        controller.isHIDSeized = false
        let hexCode = String(format: "0x%08x", UInt32(bitPattern: seizeRet))
        log("HID OPEN ERROR: Seize failed with IOReturn=\(seizeRet) (\(hexCode)). 请在「系统设置 → 隐私与安全性 → 输入监控」中允许 MicAirHotkey（如果未拦截成功，按键仍会触发系统音量+）。")
        let fallbackRet = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if fallbackRet == kIOReturnSuccess {
            log("HID OPEN FALLBACK: Opened in non-exclusive observe mode (kIOHIDOptionsTypeNone)")
        } else {
            let fallbackHex = String(format: "0x%08x", UInt32(bitPattern: fallbackRet))
            log("HID OPEN FALLBACK ERROR: IOReturn=\(fallbackRet) (\(fallbackHex))")
        }

        if hidRetryTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
            timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3))
            timer.setEventHandler {
                guard let currentManager = hidManager else { return }
                guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else { return }
                IOHIDManagerClose(currentManager, IOOptionBits(kIOHIDOptionsTypeNone))
                let retryRet = IOHIDManagerOpen(currentManager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
                if retryRet == kIOReturnSuccess {
                    controller.isHIDSeized = true
                    hidRetryTimer?.cancel()
                    hidRetryTimer = nil
                    log("HID SEIZE RECOVERED: kIOReturnSuccess (exclusive seize mode active)")
                    if keyboardTap == nil {
                        configureKeyboardTap()
                    }
                } else {
                    _ = IOHIDManagerOpen(currentManager, IOOptionBits(kIOHIDOptionsTypeNone))
                }
            }
            hidRetryTimer = timer
            timer.resume()
        }
    }
}

private func allAudioDevices() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
          dataSize > 0 else {
        return []
    }
    let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    var devices = [AudioDeviceID](repeating: 0, count: count)
    var size = dataSize
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else {
        return []
    }
    return devices
}

private func deviceHasInputChannels(_ deviceID: AudioDeviceID) -> Bool {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
          size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
        return false
    }
    let buffer = UnsafeMutableRawPointer.allocate(
        byteCount: Int(size),
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { buffer.deallocate() }
    guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, buffer) == noErr else {
        return false
    }
    let listPtr = buffer.assumingMemoryBound(to: AudioBufferList.self)
    let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
    return buffers.contains { $0.mNumberChannels > 0 }
}

private func audioDeviceName(_ deviceID: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var name: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &name) == noErr,
       let cfStr = name?.takeRetainedValue() {
        return cfStr as String
    }
    return ""
}

private func audioDeviceUID(_ deviceID: AudioDeviceID) -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var uid: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &uid) == noErr,
       let cfStr = uid?.takeRetainedValue() {
        let str = cfStr as String
        return str.isEmpty ? nil : str
    }
    return nil
}

private func audioDeviceTransportType(_ deviceID: AudioDeviceID) -> UInt32 {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var transport: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr {
        return transport
    }
    return 0
}

private func isMicAirAudioDevice(_ deviceID: AudioDeviceID) -> Bool {
    let name = audioDeviceName(deviceID).lowercased()
    return name.contains("mic air") || name.contains("insta360")
}

private func defaultInputAudioDevice() -> AudioDeviceID? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var deviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
          deviceID != AudioDeviceID(kAudioObjectUnknown) else {
        return nil
    }
    return deviceID
}

private func setDefaultInputAudioDevice(_ deviceID: AudioDeviceID) -> OSStatus {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var target = deviceID
    let size = UInt32(MemoryLayout<AudioDeviceID>.size)
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, size, &target)
}

private func isAudioDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var isRunning: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &isRunning)
    return status == noErr && isRunning != 0
}

private final class CoreAudioMicMonitor {
    private var watchedDevices: [AudioDeviceID] = []
    private var deviceRunningBlock: AudioObjectPropertyListenerBlock?
    private var systemChangeBlock: AudioObjectPropertyListenerBlock?
    private var previousNonMicAirInputUID: String?
    private var wasMicAirAudioPresent: Bool = false
    private var didSwitchDefaultInput: Bool = false
    private var pendingDefaultSyncWorkItem: DispatchWorkItem?

    var autoDefaultInputEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoDefaultInputDefaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoDefaultInputDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoDefaultInputDefaultsKey)
            log("AUDIO: Auto default input \(newValue ? "enabled" : "disabled")")
            if newValue {
                syncDefaultInputNow(force: true)
            }
        }
    }

    func start() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebindDeviceListeners()
        }
        systemChangeBlock = block

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            DispatchQueue.main,
            block
        )

        var defaultInputAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultInputAddr,
            DispatchQueue.main,
            block
        )

        rebindDeviceListeners()
    }

    private func rebindDeviceListeners() {
        if let oldBlock = deviceRunningBlock {
            var runningAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            for deviceID in watchedDevices {
                AudioObjectRemovePropertyListenerBlock(deviceID, &runningAddr, DispatchQueue.main, oldBlock)
            }
        }
        watchedDevices.removeAll()

        let allInputs = allAudioDevices().filter { deviceHasInputChannels($0) }
        let micAirInputs = allInputs.filter { isMicAirAudioDevice($0) }
        // When Mic Air is absent, only observe the current default input.
        // Watching every microphone makes an unrelated app (for example a
        // video call on a Bluetooth headset) look like Mic Air dictation.
        var targets = micAirInputs
        if let defaultID = defaultInputAudioDevice(),
           allInputs.contains(defaultID),
           !targets.contains(defaultID) {
            targets.append(defaultID)
        }

        let runningBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.updateMicActiveState()
        }
        deviceRunningBlock = runningBlock

        var runningAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for deviceID in targets {
            AudioObjectAddPropertyListenerBlock(deviceID, &runningAddr, DispatchQueue.main, runningBlock)
            watchedDevices.append(deviceID)
        }

        updateMicActiveState()
        scheduleSyncDefaultInput()
    }

    func ensureMicAirDefaultInputIfEnabled() {
        guard autoDefaultInputEnabled else { return }
        syncDefaultInputNow(force: true)
    }

    private func scheduleSyncDefaultInput() {
        pendingDefaultSyncWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pendingDefaultSyncWorkItem = nil
            self?.syncDefaultInputNow()
        }
        pendingDefaultSyncWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200), execute: item)
    }

    private func syncDefaultInputNow(force: Bool = false) {
        let allInputs = allAudioDevices().filter { deviceHasInputChannels($0) }
        let micAirInput = allInputs.first { isMicAirAudioDevice($0) }
        let currentDefault = defaultInputAudioDevice()

        guard autoDefaultInputEnabled else {
            wasMicAirAudioPresent = micAirInput != nil
            if let cur = currentDefault, !isMicAirAudioDevice(cur), let uid = audioDeviceUID(cur) {
                previousNonMicAirInputUID = uid
            }
            return
        }

        if let micAirID = micAirInput {
            let newlyConnected = !wasMicAirAudioPresent
            if newlyConnected {
                previousNonMicAirInputUID = nil
                didSwitchDefaultInput = false
            }
            wasMicAirAudioPresent = true
            // Set the device on first appearance, or after an explicit user
            // action (e.g., pressing the Mic Air button or re-enabling the toggle).
            // A later manual choice of another microphone is respected until then.
            if currentDefault != micAirID, !newlyConnected, !force,
               let currentDefault, !isMicAirAudioDevice(currentDefault),
               let uid = audioDeviceUID(currentDefault) {
                previousNonMicAirInputUID = uid
                didSwitchDefaultInput = false
            }
            if (newlyConnected || force), currentDefault != micAirID {
                let prevName: String
                if let cur = currentDefault, !isMicAirAudioDevice(cur) {
                    prevName = audioDeviceName(cur)
                    if let uid = audioDeviceUID(cur) {
                        previousNonMicAirInputUID = uid
                    }
                } else {
                    prevName = "none"
                }
                let status = setDefaultInputAudioDevice(micAirID)
                if status == noErr {
                    didSwitchDefaultInput = previousNonMicAirInputUID != nil
                    log("AUDIO: Switched default input -> \(audioDeviceName(micAirID)) (previous: \(prevName), reason=\(newlyConnected ? "connected" : "explicit"))")
                } else {
                    log("AUDIO ERROR: Failed to set default input to \(audioDeviceName(micAirID)) (status=\(status))")
                }
            }
            return
        }

        if wasMicAirAudioPresent {
            wasMicAirAudioPresent = false
            let shouldRestore = didSwitchDefaultInput
            let restoreTarget: AudioDeviceID? =
                previousNonMicAirInputUID.flatMap { prevUID in
                    allInputs.first { audioDeviceUID($0) == prevUID }
                }
                ?? allInputs.first { audioDeviceTransportType($0) == kAudioDeviceTransportTypeBuiltIn }
                ?? allInputs.first { audioDeviceTransportType($0) != kAudioDeviceTransportTypeVirtual }
                ?? allInputs.first

            if shouldRestore, let target = restoreTarget, currentDefault != target {
                let status = setDefaultInputAudioDevice(target)
                if status == noErr {
                    log("AUDIO: Mic Air disconnected, restored default input -> \(audioDeviceName(target))")
                } else {
                    log("AUDIO ERROR: Failed to restore default input to \(audioDeviceName(target)) (status=\(status))")
                }
            }
            didSwitchDefaultInput = false
        } else if let cur = currentDefault, !isMicAirAudioDevice(cur), let uid = audioDeviceUID(cur) {
            previousNonMicAirInputUID = uid
        }
    }

    private func updateMicActiveState() {
        controller.isMicAudioActive = watchedDevices.contains { isAudioDeviceRunningSomewhere($0) }
    }

    func restorePreviousDefaultInputIfNeeded() {
        guard autoDefaultInputEnabled, wasMicAirAudioPresent, didSwitchDefaultInput else { return }
        let inputs = allAudioDevices().filter { deviceHasInputChannels($0) }
        let current = defaultInputAudioDevice()
        guard let current, isMicAirAudioDevice(current) else { return }
        let restoreTarget = previousNonMicAirInputUID.flatMap { uid in
            inputs.first { audioDeviceUID($0) == uid }
        }
        ?? inputs.first { audioDeviceTransportType($0) == kAudioDeviceTransportTypeBuiltIn }
        ?? inputs.first { audioDeviceTransportType($0) != kAudioDeviceTransportTypeVirtual }
        ?? inputs.first
        guard let target = restoreTarget, target != current else { return }
        let status = setDefaultInputAudioDevice(target)
        if status == noErr {
            log("AUDIO: App exiting, restored default input -> \(audioDeviceName(target))")
        } else {
            log("AUDIO ERROR: Failed to restore default input on exit (status=\(status))")
        }
        wasMicAirAudioPresent = false
        didSwitchDefaultInput = false
    }
}

private let micMonitor = CoreAudioMicMonitor()

private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var inputSourceObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

    func applicationWillTerminate(_ notification: Notification) {
        micMonitor.restorePreviousDefaultInputIfNeeded()
        permissionTimer?.cancel()
        hidRetryTimer?.cancel()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu

        controller.onStateChanged = { [weak self] in
            self?.updateStatusButton()
        }

        PressSource.migrateModes()
        syncLaunchAtLoginPathIfNeeded()
        controller.refreshDetectedInputMethod(logAlways: true)

        let notifyName = Notification.Name(rawValue: kTISNotifySelectedKeyboardInputSourceChanged as String)
        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: notifyName,
            object: nil,
            queue: nil
        ) { _ in
            DispatchQueue.main.async {
                controller.refreshDetectedInputMethod()
            }
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            if controller.isDictating || controller.hasPendingAutoSend {
                controller.resetDictationState(reason: "system sleep")
            }
        }

        log("STARTING MicAirHotkey v4 (mic: \(PressSource.mic.mode().rawValue), mouse: \(PressSource.mouse.mode().rawValue), selection: \(controller.triggerSelection.rawValue), effective-trigger: \(controller.effectiveTrigger.rawValue), settle: \(controller.settleMs)ms, max-wait: \(controller.maxWaitMs)ms, timeout: \(controller.sessionTimeoutSec)s, log: \(logFilePath))")
        startAccessibilityMonitorIfNeeded()
        configureMouseTap()
        configureKeyboardTap()
        setupHIDManager()
        micMonitor.start()
        updateStatusButton()
    }

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }

        let symbolName: String
        let fallbackText: String
        let tooltip: String
        let activeName = controller.effectiveTrigger.displayName

        if !controller.isDeviceConnected {
            symbolName = "mic.slash"
            fallbackText = "Mic✕"
            tooltip = "MicAirHotkey - 未连接 \(controller.connectedDeviceName)（当前匹配：\(activeName)）"
        } else if controller.isMicrophoneInUse {
            symbolName = "mic.fill"
            fallbackText = "Mic●"
            if controller.isDictating {
                tooltip = "MicAirHotkey - 录音中（\(activeName)，再按一次结束）"
            } else {
                tooltip = "MicAirHotkey - 麦克风使用中（\(activeName)）"
            }
        } else {
            symbolName = "mic"
            fallbackText = "Mic"
            let modeDesc = PressSource.allCases.map { "\($0.title) \($0.mode().title)" }.joined(separator: "，")
            tooltip = "MicAirHotkey - 空闲（\(modeDesc) | \(activeName)）"
        }

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        if let baseImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MicAirHotkey"),
           let image = baseImage.withSymbolConfiguration(symbolConfig) {
            image.isTemplate = true
            button.image = image
            button.imagePosition = .imageOnly
            button.title = ""
        } else {
            button.image = nil
            button.title = fallbackText
        }
        button.toolTip = tooltip
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let deviceText = controller.isDeviceConnected
            ? "设备：\(controller.connectedDeviceName)（已连接）"
            : "设备：未连接"
        let deviceItem = NSMenuItem(title: deviceText, action: nil, keyEquivalent: "")
        deviceItem.isEnabled = false
        menu.addItem(deviceItem)

        let stateText: String
        if controller.isDictating {
            stateText = "状态：录音中..."
        } else if controller.isMicAudioActive {
            stateText = "状态：麦克风使用中..."
        } else {
            stateText = "状态：空闲"
        }
        let stateItem = NSMenuItem(title: stateText, action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        menu.addItem(stateItem)

        if !AXIsProcessTrusted() || !canPostSyntheticEvents() {
            let permissionTitle = AXIsProcessTrusted()
                ? "⚠️ 允许事件注入（辅助功能）..."
                : "⚠️ 开启辅助功能权限..."
            let permItem = NSMenuItem(title: permissionTitle, action: #selector(openAccessibilitySettings), keyEquivalent: "")
            permItem.target = self
            menu.addItem(permItem)
        }

        if !controller.isHIDSeized {
            let hidPermItem = NSMenuItem(title: "⚠️ 开启输入监控权限（防止按键调大音量）...", action: #selector(openInputMonitoringSettings), keyEquivalent: "")
            hidPermItem.target = self
            menu.addItem(hidPermItem)
        }

        menu.addItem(NSMenuItem.separator())

        for source in PressSource.allCases {
            let current = source.mode()
            let parent = menu.addItem(withTitle: "\(source.title)：\(current.title)", action: nil, keyEquivalent: "")
            let modes = NSMenu()
            for mode in HotkeyMode.allCases {
                let detail = mode == .toggleAndSend ? "自动回车" : "不自动回车"
                let item = modes.addItem(withTitle: "\(mode.title)模式（\(detail)）",
                                         action: #selector(selectMode(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = (source, mode)
                item.state = current == mode ? .on : .off
            }
            parent.submenu = modes
        }

        menu.addItem(NSMenuItem.separator())

        let autoTriggerItem = NSMenuItem(
            title: "自动识别输入法（当前：\(controller.effectiveTrigger.displayName)）",
            action: #selector(selectAutoTrigger),
            keyEquivalent: ""
        )
        autoTriggerItem.target = self
        autoTriggerItem.state = controller.triggerSelection == .auto ? .on : .off
        menu.addItem(autoTriggerItem)

        let doubaoItem = NSMenuItem(title: "固定：豆包输入法 (Fn)", action: #selector(selectDoubaoTrigger), keyEquivalent: "")
        doubaoItem.target = self
        doubaoItem.state = controller.triggerSelection == .doubaoFn ? .on : .off
        menu.addItem(doubaoItem)

        let wetypeItem = NSMenuItem(title: "固定：微信输入法 (Control)", action: #selector(selectWetypeTrigger), keyEquivalent: "")
        wetypeItem.target = self
        wetypeItem.state = controller.triggerSelection == .wetypeControl ? .on : .off
        menu.addItem(wetypeItem)

        let chatterflyItem = NSMenuItem(title: "固定：Chatterfly (左 Option)", action: #selector(selectChatterflyTrigger), keyEquivalent: "")
        chatterflyItem.target = self
        chatterflyItem.state = controller.triggerSelection == .chatterflyOption ? .on : .off
        menu.addItem(chatterflyItem)

        let chatterflyRightItem = NSMenuItem(title: "固定：Chatterfly (右 Option)", action: #selector(selectChatterflyRightTrigger), keyEquivalent: "")
        chatterflyRightItem.target = self
        chatterflyRightItem.state = controller.triggerSelection == .chatterflyRightOption ? .on : .off
        menu.addItem(chatterflyRightItem)

        let appleDictationItem = NSMenuItem(title: "固定：Apple 听写 (F5)", action: #selector(selectAppleDictationTrigger), keyEquivalent: "")
        appleDictationItem.target = self
        appleDictationItem.state = controller.triggerSelection == .appleDictation ? .on : .off
        menu.addItem(appleDictationItem)

        menu.addItem(NSMenuItem.separator())

        let mouseItem = NSMenuItem(title: "鼠标按键绑定", action: nil, keyEquivalent: "")
        let choices = NSMenu()
        for number in [0, 3, 4] {
            let title = number == 0 ? "关闭" : "\(number) 号键"
            let item = choices.addItem(withTitle: title, action: #selector(selectMouseButton(_:)), keyEquivalent: "")
            item.target = self
            item.tag = number
            item.state = mouseButton == number ? .on : .off
        }
        if mouseButton != 0 && mouseTap == nil {
            mouseItem.title += "（未监听，重选可重试）"
        }
        mouseItem.submenu = choices
        menu.addItem(mouseItem)

        let autoInputItem = NSMenuItem(title: "连接时自动设为默认输入", action: #selector(toggleAutoDefaultInput), keyEquivalent: "")
        autoInputItem.target = self
        autoInputItem.state = micMonitor.autoDefaultInputEnabled ? .on : .off
        menu.addItem(autoInputItem)

        let resetItem = NSMenuItem(title: "重置录音状态", action: #selector(resetStateAction), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = isLaunchAtLoginEnabled() ? .on : .off
        menu.addItem(loginItem)

        let logItem = NSMenuItem(title: "打开运行日志", action: #selector(openLogFile), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出 MicAirHotkey", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let (source, mode) = sender.representedObject as? (PressSource, HotkeyMode) else { return }
        UserDefaults.standard.set(mode.rawValue, forKey: source.rawValue)
        log("MODE CHANGED: \(source.title) \(mode.rawValue)")
        updateStatusButton()
    }

    @objc private func selectAutoTrigger() {
        controller.triggerSelection = .auto
        controller.refreshDetectedInputMethod(logAlways: true)
    }

    @objc private func selectDoubaoTrigger() {
        controller.triggerSelection = .doubaoFn
    }

    @objc private func selectWetypeTrigger() {
        controller.triggerSelection = .wetypeControl
    }

    @objc private func selectChatterflyTrigger() {
        controller.triggerSelection = .chatterflyOption
    }

    @objc private func selectChatterflyRightTrigger() {
        controller.triggerSelection = .chatterflyRightOption
    }

    @objc private func selectAppleDictationTrigger() {
        controller.triggerSelection = .appleDictation
    }

    @objc private func selectMouseButton(_ sender: NSMenuItem) {
        mouseButton = normalizedMouseButton(sender.tag)
        UserDefaults.standard.set(mouseButton, forKey: mouseButtonKey)
        configureMouseTap()
    }

    @objc private func toggleAutoDefaultInput() {
        micMonitor.autoDefaultInputEnabled = !micMonitor.autoDefaultInputEnabled
    }

    @objc private func resetStateAction() {
        controller.resetDictationState()
    }

    @objc private func toggleLaunchAtLogin() {
        setLaunchAtLoginEnabled(!isLaunchAtLoginEnabled())
    }

    @objc private func openLogFile() {
        NSWorkspace.shared.open(URL(fileURLWithPath: logFilePath))
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

private func runSelfTest() -> Bool {
    var failures: [String] = []
    func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        if !condition() { failures.append(name) }
    }

    check(normalizedMouseButton(0) == 0, "mouse button 0 remains disabled")
    check(normalizedMouseButton(3) == 3, "mouse button 3 remains valid")
    check(normalizedMouseButton(4) == 4, "mouse button 4 remains valid")
    check(normalizedMouseButton(2) == 4, "invalid mouse button falls back to 4")

    let systemElement = AXUIElementCreateSystemWide()
    let emptyText = TextSnapshot(
        text: "",
        charCount: nil,
        appPID: 1,
        element: systemElement,
        role: kAXTextFieldRole as String,
        subrole: "",
        selectedRange: CFRange(location: 0, length: 0),
        isRangeSettable: true
    )
    let oneCharacter = TextSnapshot(
        text: nil,
        charCount: 1,
        appPID: 1,
        element: systemElement,
        role: kAXTextFieldRole as String,
        subrole: "",
        selectedRange: nil,
        isRangeSettable: false
    )
    let zeroCharacters = TextSnapshot(
        text: nil,
        charCount: 0,
        appPID: 1,
        element: systemElement,
        role: kAXTextFieldRole as String,
        subrole: "",
        selectedRange: nil,
        isRangeSettable: false
    )
    check(emptyText.isEmptyTextInput, "empty AX value is empty")
    check(!oneCharacter.isEmptyTextInput, "one AX character is not empty")
    check(zeroCharacters.isEmptyTextInput, "zero AX characters are empty")
    check(isLikelyNewlineInsertion(before: emptyText, after: TextSnapshot(
        text: "\n",
        charCount: nil,
        appPID: 1,
        element: systemElement,
        role: kAXTextFieldRole as String,
        subrole: "",
        selectedRange: nil,
        isRangeSettable: false
    )), "newline insertion is detected")

    check(VoiceTrigger.doubaoFn.matchesPhysicalKeyCode(63), "Fn key mapping")
    check(VoiceTrigger.wetypeControl.matchesPhysicalKeyCode(59), "left Control mapping")
    check(VoiceTrigger.wetypeControl.matchesPhysicalKeyCode(62), "right Control mapping")
    check(VoiceTrigger.appleDictation.matchesPhysicalKeyCode(176), "F5 mapping")
    check(HotkeyMode(rawValue: "auto-send") == .toggleAndSend, "auto-send mode parsing")
    check(HotkeyMode(rawValue: "toggle-only") == .toggleOnly, "toggle-only mode parsing")

    if failures.isEmpty {
        log("SELF-TEST: PASS (\(canPostSyntheticEvents() ? "event-post-access=granted" : "event-post-access=not-granted"))")
        return true
    }
    log("SELF-TEST: FAIL (\(failures.count)): \(failures.joined(separator: ", "))")
    return false
}

private func parseArgs() -> (
    settleMs: Int,
    maxWaitMs: Int,
    timeoutSec: Int,
    testTrigger: VoiceTrigger?,
    testReturn: Bool,
    selfTest: Bool
) {
    var settleMs = 280
    var maxWaitMs = 4500
    var timeoutSec = 180
    var testTrigger: VoiceTrigger?
    var testReturn = false
    var selfTest = false
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--settle-ms":
            if i + 1 < args.count, let parsed = Int(args[i + 1]), parsed >= 0 {
                settleMs = min(parsed, 10_000)
                if parsed != settleMs { log("WARN: --settle-ms capped at 10000ms") }
                i += 1
            } else {
                log("WARN: Invalid --settle-ms argument, using default 280ms")
            }
        case "--max-wait-ms":
            if i + 1 < args.count, let parsed = Int(args[i + 1]), parsed > 0 {
                maxWaitMs = min(parsed, 120_000)
                if parsed != maxWaitMs { log("WARN: --max-wait-ms capped at 120000ms") }
                i += 1
            } else {
                log("WARN: Invalid --max-wait-ms argument, using default 4500ms")
            }
        case "--timeout-sec":
            if i + 1 < args.count, let parsed = Int(args[i + 1]), parsed > 0 {
                timeoutSec = min(parsed, 86_400)
                if parsed != timeoutSec { log("WARN: --timeout-sec capped at 86400s") }
                i += 1
            } else {
                log("WARN: Invalid --timeout-sec argument, using default 180s")
            }
        case "--test-fn":
            testTrigger = .doubaoFn
        case "--test-control":
            testTrigger = .wetypeControl
        case "--test-option":
            testTrigger = .chatterflyOption
        case "--test-right-option":
            testTrigger = .chatterflyRightOption
        case "--test-dictation":
            testTrigger = .appleDictation
        case "--test-return":
            testReturn = true
        case "--self-test":
            selfTest = true
        default:
            if !args[i].hasPrefix("-psn_") {
                log("WARN: Unknown argument '\(args[i])'")
            }
        }
        i += 1
    }
    return (settleMs, maxWaitMs, timeoutSec, testTrigger, testReturn, selfTest)
}

private let config = parseArgs()
controller.settleMs = config.settleMs
controller.maxWaitMs = config.maxWaitMs
controller.sessionTimeoutSec = config.timeoutSec

if config.selfTest {
    exit(runSelfTest() ? 0 : 1)
}

if let trigger = config.testTrigger {
    log("TEST: Sending \(trigger.rawValue) tap")
    sendModifierTap(trigger, synchronous: true)
    exit(0)
}

if config.testReturn {
    log("TEST: Sending Return key")
    sendReturnKey(synchronous: true)
    exit(0)
}

if let bundleID = Bundle.main.bundleIdentifier {
    let currentPID = ProcessInfo.processInfo.processIdentifier
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != currentPID }
    if !others.isEmpty {
        let pids = others.map { String($0.processIdentifier) }.joined(separator: ",")
        log("EXIT: Another MicAirHotkey instance is already running (PID=\(pids))")
        exit(0)
    }
}

let app = NSApplication.shared
private let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.accessory)
app.run()
