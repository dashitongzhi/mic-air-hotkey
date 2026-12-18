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
    let dir = NSHomeDirectory() + "/Library/Logs"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir + "/MicAirHotkey.log"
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
        return (.doubaoFn, sourceID)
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

private struct TextSnapshot: Equatable {
    let text: String?
    let charCount: Int?
    let appPID: pid_t
    let element: AXUIElement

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
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let charCount = charCount {
            return charCount <= 1
        }
        return false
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
    return TextSnapshot(text: text, charCount: charCount, appPID: pid, element: focusedElement)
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

private func sendModifierTap(_ trigger: VoiceTrigger, synchronous: Bool = false, wakeIMEFocus: Bool = false) {
    let work = {
        guard let source = CGEventSource(stateID: .privateState) else {
            log("ERROR: Failed to create CGEventSource for \(trigger.rawValue)")
            return
        }
        if wakeIMEFocus {
            // Send a harmless Right Arrow on empty text inputs so Chromium/Electron
            // re-activates IMKTextInput before Doubao receives Fn.
            if let wakeDown = CGEvent(keyboardEventSource: source, virtualKey: 124, keyDown: true) {
                wakeDown.flags = []
                wakeDown.post(tap: .cghidEventTap)
            }
            usleep(10_000)
            if let wakeUp = CGEvent(keyboardEventSource: source, virtualKey: 124, keyDown: false) {
                wakeUp.flags = []
                wakeUp.post(tap: .cghidEventTap)
            }
            usleep(30_000)
        }
        if trigger.isModifierKey {
            if let down = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: true) {
                down.type = .flagsChanged
                down.flags = trigger.downFlags
                down.post(tap: .cghidEventTap)
            } else {
                log("ERROR: Failed to create keyDown CGEvent for \(trigger.rawValue)")
            }
            usleep(65_000)
            if let up = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: false) {
                up.type = .flagsChanged
                up.flags = []
                up.post(tap: .cghidEventTap)
            } else {
                log("ERROR: Failed to create keyUp CGEvent for \(trigger.rawValue)")
            }
        } else {
            if let down = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: true) {
                down.flags = []
                down.post(tap: .cghidEventTap)
            } else {
                log("ERROR: Failed to create keyDown CGEvent for \(trigger.rawValue)")
            }
            usleep(30_000)
            if let up = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: false) {
                up.flags = []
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

private func sendReturnKey(synchronous: Bool = false) {
    let work = {
        guard let source = CGEventSource(stateID: .privateState) else {
            log("ERROR: Failed to create CGEventSource for Return key")
            return
        }
        if let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true) {
            down.flags = []
            down.post(tap: .cghidEventTap)
        } else {
            log("ERROR: Failed to create Return keyDown CGEvent")
        }
        usleep(20_000)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) {
            up.flags = []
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
    private var sendGeneration: Int = 0
    private var sawMicAudioActiveDuringDictation: Bool = false
    private var startedWhileMicWasActive: Bool = false
    private var startedFromExternalPressMode: HotkeyMode?
    private var micInactiveResetWorkItem: DispatchWorkItem?
    private var timeoutWorkItem: DispatchWorkItem?
    private var fallbackWorkItem: DispatchWorkItem?
    private var verifyWorkItem: DispatchWorkItem?
    private var pollTimer: DispatchSourceTimer?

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
                timeoutWorkItem?.cancel()
                timeoutWorkItem = nil
                micInactiveResetWorkItem?.cancel()
                micInactiveResetWorkItem = nil
                sawMicAudioActiveDuringDictation = false
                startedWhileMicWasActive = false
                startedFromExternalPressMode = nil
                activeTrigger = nil
                isDictating = false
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
            micInactiveResetWorkItem?.cancel()
            micInactiveResetWorkItem = nil
            if isDictating {
                sawMicAudioActiveDuringDictation = true
            }
            return
        }
        guard isDictating, sawMicAudioActiveDuringDictation else { return }
        let elapsedSinceStart = Date().timeIntervalSince(speechStartTime)
        if startedWhileMicWasActive,
           elapsedSinceStart <= 1.5,
           startedFromExternalPressMode == .toggleAndSend {
            let pressBaseline = startSnapshot
            let stopTime = Date()
            let stopFrontAppPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let stopSnapshot = readFocusedTextSnapshot()
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            micInactiveResetWorkItem?.cancel()
            micInactiveResetWorkItem = nil
            sawMicAudioActiveDuringDictation = false
            startedWhileMicWasActive = false
            startedFromExternalPressMode = nil
            activeTrigger = nil
            isDictating = false
            cancelPendingAutoSend()
            log("EVENT: Mic stopped \(Int(elapsedSinceStart * 1000))ms after press while mic was already active -> treating as stop of external dictation (ax=\(stopSnapshot?.lengthDesc ?? "unavailable"))")
            startAutoSendWatcher(
                stopTime: stopTime,
                speechSec: max(1.0, elapsedSinceStart),
                stopFrontAppPID: stopFrontAppPID,
                stopSnapshot: stopSnapshot,
                baselineSnapshot: pressBaseline,
                treatExistingTextAsReady: true
            )
            return
        }
        micInactiveResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.micInactiveResetWorkItem = nil
            guard self.isDictating, !self.isMicAudioActive else { return }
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
        if hadPending, let reason = reason {
            log("EVENT: Pending auto-send cancelled (\(reason))")
        }
    }

    func resetDictationState(reason: String = "manual") {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        micInactiveResetWorkItem?.cancel()
        micInactiveResetWorkItem = nil
        sawMicAudioActiveDuringDictation = false
        startedWhileMicWasActive = false
        startedFromExternalPressMode = nil
        activeTrigger = nil
        isDictating = false
        cancelPendingAutoSend()
        log("STATE: Dictation state reset to idle (\(reason))")
    }

    private func scheduleSessionTimeout() {
        timeoutWorkItem?.cancel()
        let timeoutSec = sessionTimeoutSec
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isDictating else { return }
            self.micInactiveResetWorkItem?.cancel()
            self.micInactiveResetWorkItem = nil
            self.sawMicAudioActiveDuringDictation = false
            self.startedWhileMicWasActive = false
            self.startedFromExternalPressMode = nil
            self.activeTrigger = nil
            self.isDictating = false
            self.timeoutWorkItem = nil
            log("STATE: Dictation session timed out (\(timeoutSec)s) -> reset to idle")
        }
        timeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeoutSec), execute: item)
    }

    private func sendReturnWithVerify(snapshotAtSend: TextSnapshot?) {
        sendReturnKey()
        guard let beforeSend = snapshotAtSend else { return }
        let expectedGen = sendGeneration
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
            if current.isNonEmpty && current != beforeSend {
                if let beforeLen = beforeSend.textLength,
                   let currentLen = current.textLength,
                   currentLen < beforeLen {
                    log("EVENT: Text shortened after Return (\(beforeSend.lengthDesc) -> \(current.lengthDesc)) -> skip retry")
                    return
                }
                log("EVENT: Text updated during Return (\(current.lengthDesc)) -> retrying Return once")
                sendReturnKey()
            } else if current.isNonEmpty && current == beforeSend {
                let hasSubstantiveText: Bool
                if let text = current.text {
                    hasSubstantiveText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } else {
                    hasSubstantiveText = (current.charCount ?? 0) > 1
                }
                if hasSubstantiveText {
                    log("EVENT: Text unchanged after Return (\(current.lengthDesc)) -> retrying Return once")
                    sendReturnKey()
                }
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

        if !isDictating {
            if isAwaitingAutoSend && mode == .toggleAndSend {
                cancelPendingAutoSend()
                let snap = readFocusedTextSnapshot()
                log("EVENT: Press while awaiting auto-send (source=\(sourceName)) -> sending Return immediately (ax=\(snap?.lengthDesc ?? "unavailable"))")
                sendReturnWithVerify(snapshotAtSend: snap)
                return
            }
            cancelPendingAutoSend(reason: "new press from \(sourceName)")
            if source == .mic {
                micMonitor.ensureMicAirDefaultInputIfEnabled()
            }
            let trigger = effectiveTrigger
            activeTrigger = trigger
            isDictating = true
            speechStartTime = now
            micInactiveResetWorkItem?.cancel()
            micInactiveResetWorkItem = nil
            sawMicAudioActiveDuringDictation = isMicAudioActive
            startedWhileMicWasActive = isMicAudioActive
            startedFromExternalPressMode = mode
            startSnapshot = readFocusedTextSnapshot()
            let shouldWakeIME = startSnapshot?.isEmptyTextInput == true
            if shouldWakeIME, let element = startSnapshot?.element {
                AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            log("EVENT: Start dictation (source=\(sourceName), mode=\(mode.rawValue), trigger=\(trigger.rawValue)\(shouldWakeIME ? ", wake-ime=true" : "")) -> sending tap (ax: \(startSnapshot?.lengthDesc ?? "unavailable"))")
            sendModifierTap(trigger, wakeIMEFocus: shouldWakeIME)
            scheduleSessionTimeout()
        } else {
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            micInactiveResetWorkItem?.cancel()
            micInactiveResetWorkItem = nil
            sawMicAudioActiveDuringDictation = false
            startedWhileMicWasActive = false
            startedFromExternalPressMode = nil
            let trigger = activeTrigger ?? effectiveTrigger
            activeTrigger = nil
            isDictating = false
            cancelPendingAutoSend()

            let stopTime = Date()
            let speechSec = max(0.0, stopTime.timeIntervalSince(speechStartTime))

            if mode == .toggleOnly {
                log("EVENT: Stop dictation (source=\(sourceName), toggle-only, trigger=\(trigger.rawValue), speech=\(String(format: "%.1f", speechSec))s) -> sending tap")
                sendModifierTap(trigger)
                return
            }

            let stopFrontAppPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let stopSnapshot = readFocusedTextSnapshot()
            log("EVENT: Stop dictation (source=\(sourceName), trigger=\(trigger.rawValue)) -> sending tap (speech=\(String(format: "%.1f", speechSec))s, ax=\(stopSnapshot?.lengthDesc ?? "unavailable"))")
            sendModifierTap(trigger)
            startAutoSendWatcher(
                stopTime: stopTime,
                speechSec: speechSec,
                stopFrontAppPID: stopFrontAppPID,
                stopSnapshot: stopSnapshot,
                baselineSnapshot: startSnapshot,
                treatExistingTextAsReady: false
            )
        }
    }

    private func startAutoSendWatcher(
        stopTime: Date,
        speechSec: Double,
        stopFrontAppPID: pid_t,
        stopSnapshot: TextSnapshot?,
        baselineSnapshot: TextSnapshot?,
        treatExistingTextAsReady: Bool
    ) {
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
                self?.fallbackWorkItem = nil
                if stopFrontAppPID != 0,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier != stopFrontAppPID {
                    log("EVENT: Frontmost app changed during fallback -> cancel auto-send")
                    return
                }
                log("EVENT: Auto-send (fallback, ax unavailable, delay=\(dynamicFallbackMs)ms) -> sending Return")
                sendReturnKey()
            }
            fallbackWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(dynamicFallbackMs), execute: item)
            return
        }

        let alreadyUpdatedBeforeStop = initialStopSnap.isNonEmpty && (treatExistingTextAsReady || initialStopSnap != baselineSnapshot)
        let axFallbackMs = alreadyUpdatedBeforeStop
            ? min(maxWaitMs, 900)
            : min(maxWaitMs, max(1800, Int(speechSec * 350.0) + 1200))
        let settleThresholdMs = settleMs
        let startSnapAtStart = baselineSnapshot
        var lastObservedSnapshot = initialStopSnap
        var lastChangeTime = stopTime
        var sawPostStopChange = false

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let tickNow = Date()
            let elapsedSinceStopMs = Int(tickNow.timeIntervalSince(stopTime) * 1000.0)

            if initialStopSnap.appPID != 0,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != initialStopSnap.appPID {
                self.cancelPendingAutoSend()
                log("EVENT: Frontmost app changed while waiting -> cancel auto-send")
                return
            }

            if let current = readFocusedTextSnapshot() {
                if !current.isSameFocus(as: initialStopSnap) {
                    self.cancelPendingAutoSend()
                    log("EVENT: Focused element changed while waiting -> cancel auto-send")
                    return
                }
                if current != lastObservedSnapshot {
                    lastObservedSnapshot = current
                    lastChangeTime = tickNow
                    sawPostStopChange = true
                    log("AX: Text updated (\(current.lengthDesc))")
                }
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
            if sawPostStopChange && settledMs >= effectiveSettleMs {
                let snapshotAtSend = lastObservedSnapshot
                self.cancelPendingAutoSend()
                log("EVENT: Text settled (\(effectiveSettleMs)ms after update) -> sending Return")
                self.sendReturnWithVerify(snapshotAtSend: snapshotAtSend)
            } else if elapsedSinceStopMs >= axFallbackMs {
                self.cancelPendingAutoSend()
                if !sawPostStopChange && !lastObservedSnapshot.isNonEmpty && startSnapAtStart?.isNonEmpty != true {
                    log("EVENT: Input remained empty -> skip auto-send")
                    return
                }
                let snapshotAtSend = lastObservedSnapshot
                log("EVENT: Auto-send (ax fallback after \(axFallbackMs)ms) -> sending Return")
                self.sendReturnWithVerify(snapshotAtSend: snapshotAtSend)
            }
        }
        pollTimer = timer
        timer.resume()
    }
}

private let controller = HotkeyController()

private let mouseButtonKey = "MicAirHotkeyMouseButton"
private var mouseButton = UserDefaults.standard.object(forKey: mouseButtonKey) as? Int ?? 4
private var mouseTap: CFMachPort?
private var capturedButton: Int?

private func configureMouseTap() {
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
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    log("MOUSE: listening for button \(mouseButton)")
}

private var hidManager: IOHIDManager?
private var permissionTimer: DispatchSourceTimer?
private var hidRetryTimer: DispatchSourceTimer?

private func deviceName(_ device: IOHIDDevice) -> String {
    if let prop = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String {
        return prop
    }
    return "Insta360 Mic Air RX"
}

private let onDeviceMatched: IOHIDDeviceCallback = { _, _, _, device in
    let name = deviceName(device)
    controller.connectedDeviceName = name
    controller.isDeviceConnected = true
    log("DEVICE CONNECTED: \(name) (VID=0x\(String(targetVendorID, radix: 16)), PID=0x\(String(targetProductID, radix: 16)))")
}

private let onDeviceRemoved: IOHIDDeviceCallback = { _, _, _, device in
    let name = deviceName(device)
    controller.isDeviceConnected = false
    log("DEVICE DISCONNECTED: \(name)")
    if controller.isDictating || controller.hasPendingAutoSend {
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
                syncDefaultInputNow()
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
        let targets = micAirInputs.isEmpty ? allInputs : micAirInputs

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
        syncDefaultInputNow()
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

    private func syncDefaultInputNow() {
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
            wasMicAirAudioPresent = true
            if currentDefault != micAirID {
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
                    log("AUDIO: Switched default input -> \(audioDeviceName(micAirID)) (previous: \(prevName))")
                } else {
                    log("AUDIO ERROR: Failed to set default input to \(audioDeviceName(micAirID)) (status=\(status))")
                }
            }
            return
        }

        if wasMicAirAudioPresent {
            wasMicAirAudioPresent = false
            let restoreTarget: AudioDeviceID? =
                previousNonMicAirInputUID.flatMap { prevUID in
                    allInputs.first { audioDeviceUID($0) == prevUID }
                }
                ?? allInputs.first { audioDeviceTransportType($0) == kAudioDeviceTransportTypeBuiltIn }
                ?? allInputs.first { audioDeviceTransportType($0) != kAudioDeviceTransportTypeVirtual }
                ?? allInputs.first

            if let target = restoreTarget, currentDefault != target {
                let status = setDefaultInputAudioDevice(target)
                if status == noErr {
                    log("AUDIO: Mic Air disconnected, restored default input -> \(audioDeviceName(target))")
                } else {
                    log("AUDIO ERROR: Failed to restore default input to \(audioDeviceName(target)) (status=\(status))")
                }
            }
        } else if let cur = currentDefault, !isMicAirAudioDevice(cur), let uid = audioDeviceUID(cur) {
            previousNonMicAirInputUID = uid
        }
    }

    private func updateMicActiveState() {
        controller.isMicAudioActive = watchedDevices.contains { isAudioDeviceRunningSomewhere($0) }
    }
}

private let micMonitor = CoreAudioMicMonitor()

private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var inputSourceObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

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

        if !AXIsProcessTrusted() {
            let permItem = NSMenuItem(title: "⚠️ 开启辅助功能权限...", action: #selector(openAccessibilitySettings), keyEquivalent: "")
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
        mouseButton = sender.tag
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

private func parseArgs() -> (settleMs: Int, maxWaitMs: Int, timeoutSec: Int, testTrigger: VoiceTrigger?, testReturn: Bool) {
    var settleMs = 280
    var maxWaitMs = 4500
    var timeoutSec = 180
    var testTrigger: VoiceTrigger?
    var testReturn = false
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--settle-ms":
            if i + 1 < args.count, let parsed = Int(args[i + 1]), parsed >= 0 {
                settleMs = parsed
                i += 1
            } else {
                log("WARN: Invalid --settle-ms argument, using default 280ms")
            }
        case "--max-wait-ms":
            if i + 1 < args.count, let parsed = Int(args[i + 1]), parsed > 0 {
                maxWaitMs = parsed
                i += 1
            } else {
                log("WARN: Invalid --max-wait-ms argument, using default 4500ms")
            }
        case "--timeout-sec":
            if i + 1 < args.count, let parsed = Int(args[i + 1]), parsed > 0 {
                timeoutSec = parsed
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
        default:
            if !args[i].hasPrefix("-psn_") {
                log("WARN: Unknown argument '\(args[i])'")
            }
        }
        i += 1
    }
    return (settleMs, maxWaitMs, timeoutSec, testTrigger, testReturn)
}

private let config = parseArgs()
controller.settleMs = config.settleMs
controller.maxWaitMs = config.maxWaitMs
controller.sessionTimeoutSec = config.timeoutSec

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
