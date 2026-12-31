import Foundation
import AppKit
import Carbon
import CoreAudio
import IOBluetooth
import IOKit.hid
import IOKit.hidsystem
import CoreGraphics
import ApplicationServices

private let targetVendorID = 0x10d6   // 4310 (Actions / Insta360 Mic Air RX)
private let targetProductID = 0x4803  // 18435
private let usagePageConsumer: UInt32 = 0x0C
private let usageConsumerControl: UInt32 = 0x01
private let usageVolumeIncrement: UInt32 = 0xE9
private let triggerSelectionDefaultsKey = "MicAirHotkeyTriggerSelection"
private let lastMatchedTriggerDefaultsKey = "MicAirHotkeyLastMatchedTrigger"
private let customShortcutDefaultsKey = "MicAirHotkeyCustomShortcut"
private let autoDefaultInputDefaultsKey = "MicAirHotkeyAutoDefaultInput"
private let pausedDefaultsKey = "MicAirHotkeyPaused"
private let mouseMultiTapDefaultsKey = "MicAirHotkeyMouseMultiTap"
private let btDirectEnabledDefaultsKey = "MicAirHotkeyBTDirectEnabled"
private let launchAgentLabel = "com.kral.mic-air-hotkey"
private let axMessagingTimeoutSec: Float = 0.05
private let singleInstanceLockDir: String = {
    NSHomeDirectory() + "/Library/Caches/\(launchAgentLabel)"
}()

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

private func isSecureInputActive() -> Bool {
    IsSecureEventInputEnabled()
}

private func monotonicTimeMs() -> Int64 {
    Int64(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1_000_000)
}

private func hostTimeToMonotonicMs(_ ticks: UInt64) -> Int64 {
    ticks != 0 ? Int64(AudioConvertHostTimeToNanos(ticks) / 1_000_000) : monotonicTimeMs()
}

private func normalizedMouseButton(_ value: Int) -> Int {
    [0, 3, 4].contains(value) ? value : 4
}

private final class SingleInstanceLock {
    private var fd: Int32 = -1

    func acquire(directory: String = singleInstanceLockDir) -> Bool {
        if fd >= 0 { return true }
        do {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return false
        }
        let path = (directory as NSString).appendingPathComponent("instance.lock")
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return false }
        var st = stat()
        guard fstat(descriptor, &st) == 0,
              st.st_uid == getuid(),
              (st.st_mode & S_IFMT) == S_IFREG,
              flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            return false
        }
        fd = descriptor
        return true
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }
}

private let userPointerEventTypes: [CGEventType] = [
    .leftMouseDown,
    .rightMouseDown,
    .scrollWheel
]
private let userKeyboardEventTypes: [CGEventType] = [
    .keyDown,
    .flagsChanged
]

private var physicalPointerEventCounter: UInt32 = 0
private var physicalKeyboardEventCounter: UInt32 = 0
private var physicalEventTapActive: Bool = false

private func currentEventCounters(_ types: [CGEventType]) -> [UInt32] {
    types.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) }
}

private func currentUserPointerStamp() -> [UInt32] {
    if physicalEventTapActive {
        return [physicalPointerEventCounter]
    }
    return currentEventCounters(userPointerEventTypes)
}

private func currentUserKeyboardStamp() -> [UInt32] {
    if physicalEventTapActive {
        return [physicalKeyboardEventCounter]
    }
    return currentEventCounters(userKeyboardEventTypes)
}

private struct UserActivityGuard {
    let initialPointerStamp: [UInt32]
    private var keyboardBaselineStamp: [UInt32]?
    private var keyboardBaselineSynthVersion: UInt64?

    init(pointerStamp: [UInt32]) {
        self.initialPointerStamp = pointerStamp
    }

    mutating func detectIntervention(
        pointerStamp: [UInt32],
        keyboardStamp: [UInt32],
        syntheticActive: Bool,
        syntheticVersion: UInt64
    ) -> String? {
        if pointerStamp != initialPointerStamp {
            return "pointer/scroll activity"
        }
        if syntheticActive {
            keyboardBaselineStamp = nil
            keyboardBaselineSynthVersion = nil
            return nil
        }
        if keyboardBaselineStamp == nil || keyboardBaselineSynthVersion != syntheticVersion {
            keyboardBaselineStamp = keyboardStamp
            keyboardBaselineSynthVersion = syntheticVersion
            return nil
        }
        if keyboardStamp != keyboardBaselineStamp {
            return "keyboard activity"
        }
        return nil
    }
}

private enum MultiTapAction: Int, Equatable {
    case single = 1
    case double = 2
    case triple = 3
}

private struct MultiTapRecognizer {
    private(set) var count: Int = 0
    private(set) var isDown: Bool = false
    private(set) var deadlineMs: Int64?
    private var downTimeMs: Int64 = 0
    private var lastTimeMs: Int64 = 0
    private var blockedUntilMs: Int64 = -1

    let intervalMs: Int64
    let maxHoldMs: Int64 = 700
    let minEdgeGapMs: Int64 = 80
    let postReleaseGraceMs: Int64 = 140
    let doubleTripleGraceMs: Int64 = 80
    let resolveLatenessLimitMs: Int64 = 200

    init(intervalMs: Int64 = 320) {
        self.intervalMs = intervalMs
    }

    func isBlocked(at nowMs: Int64) -> Bool {
        nowMs <= blockedUntilMs
    }

    mutating func interrupt(at nowMs: Int64) {
        reset()
        lastTimeMs = max(lastTimeMs, nowMs)
        blockedUntilMs = lastTimeMs + intervalMs + doubleTripleGraceMs
    }

    private mutating func reset() {
        count = 0
        isDown = false
        deadlineMs = nil
    }

    mutating func update(pressed: Bool, at nowMs: Int64) {
        guard nowMs >= lastTimeMs else {
            interrupt(at: lastTimeMs)
            return
        }
        lastTimeMs = nowMs
        if isBlocked(at: nowMs) {
            if pressed { interrupt(at: nowMs) }
            return
        }
        guard pressed != isDown else { return }
        if pressed {
            if let deadline = deadlineMs, nowMs > deadline {
                interrupt(at: nowMs)
                return
            }
            guard count < 3, count == 0 || nowMs - downTimeMs >= minEdgeGapMs else {
                interrupt(at: nowMs)
                return
            }
            downTimeMs = nowMs
            isDown = true
            deadlineMs = nowMs + maxHoldMs
        } else {
            guard nowMs - downTimeMs < maxHoldMs else {
                interrupt(at: nowMs)
                return
            }
            isDown = false
            count += 1
            let grace: Int64 = count == 2 ? doubleTripleGraceMs : 0
            deadlineMs = max(downTimeMs + intervalMs, nowMs + postReleaseGraceMs) + grace
        }
    }

    mutating func resolve(at nowMs: Int64) -> MultiTapAction? {
        guard let deadline = deadlineMs, nowMs >= deadline else { return nil }
        guard nowMs >= lastTimeMs, !isDown, nowMs - deadline <= resolveLatenessLimitMs else {
            interrupt(at: nowMs)
            return nil
        }
        lastTimeMs = nowMs
        let resolved = MultiTapAction(rawValue: count)
        reset()
        return resolved
    }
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

private struct CustomShortcut: Codable, Equatable {
    let keyCode: CGKeyCode
    let modifiersRawValue: UInt64

    static let allowedModifierMask: CGEventFlags = [
        .maskControl, .maskAlternate, .maskShift, .maskCommand
    ]

    static let codexDefault = CustomShortcut(
        keyCode: 2, // D
        modifiers: [.maskControl, .maskAlternate]
    )

    private struct StandaloneModifierInfo {
        let keyCode: CGKeyCode
        let logicalFlag: CGEventFlags
        let downFlags: CGEventFlags
        let label: String
    }

    private static let standaloneModifiers: [StandaloneModifierInfo] = [
        StandaloneModifierInfo(
            keyCode: 59,
            logicalFlag: .maskControl,
            downFlags: [.maskControl, CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))],
            label: "左 ⌃"
        ),
        StandaloneModifierInfo(
            keyCode: 62,
            logicalFlag: .maskControl,
            downFlags: [.maskControl, CGEventFlags(rawValue: UInt64(NX_DEVICERCTLKEYMASK))],
            label: "右 ⌃"
        ),
        StandaloneModifierInfo(
            keyCode: 58,
            logicalFlag: .maskAlternate,
            downFlags: [.maskAlternate, CGEventFlags(rawValue: UInt64(NX_DEVICELALTKEYMASK))],
            label: "左 ⌥"
        ),
        StandaloneModifierInfo(
            keyCode: 61,
            logicalFlag: .maskAlternate,
            downFlags: [.maskAlternate, CGEventFlags(rawValue: UInt64(NX_DEVICERALTKEYMASK))],
            label: "右 ⌥"
        ),
        StandaloneModifierInfo(
            keyCode: 56,
            logicalFlag: .maskShift,
            downFlags: [.maskShift, CGEventFlags(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))],
            label: "左 ⇧"
        ),
        StandaloneModifierInfo(
            keyCode: 60,
            logicalFlag: .maskShift,
            downFlags: [.maskShift, CGEventFlags(rawValue: UInt64(NX_DEVICERSHIFTKEYMASK))],
            label: "右 ⇧"
        ),
        StandaloneModifierInfo(
            keyCode: 55,
            logicalFlag: .maskCommand,
            downFlags: [.maskCommand, CGEventFlags(rawValue: UInt64(NX_DEVICELCMDKEYMASK))],
            label: "左 ⌘"
        ),
        StandaloneModifierInfo(
            keyCode: 54,
            logicalFlag: .maskCommand,
            downFlags: [.maskCommand, CGEventFlags(rawValue: UInt64(NX_DEVICERCMDKEYMASK))],
            label: "右 ⌘"
        ),
        StandaloneModifierInfo(
            keyCode: 63,
            logicalFlag: .maskSecondaryFn,
            downFlags: .maskSecondaryFn,
            label: "Fn"
        )
    ]

    private static let chordModifierOrder: [(CGKeyCode, CGEventFlags)] = [
        (59, .maskControl),
        (58, .maskAlternate),
        (56, .maskShift),
        (55, .maskCommand)
    ]

    private static let safeBareSpecialKeys: Set<CGKeyCode> = [
        64, 71, 79, 80, 90,
        96, 97, 98, 99, 100, 101, 103, 105, 106, 107, 109, 111, 113, 114,
        115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 176
    ]

    init(keyCode: CGKeyCode, modifiers: CGEventFlags = []) {
        self.keyCode = keyCode
        self.modifiersRawValue = modifiers.intersection(Self.allowedModifierMask).rawValue
    }

    var modifiers: CGEventFlags {
        CGEventFlags(rawValue: modifiersRawValue)
    }

    private var standaloneInfo: StandaloneModifierInfo? {
        Self.standaloneModifiers.first { $0.keyCode == keyCode }
    }

    var isStandaloneModifier: Bool {
        standaloneInfo != nil
    }

    var standaloneLogicalFlag: CGEventFlags {
        standaloneInfo?.logicalFlag ?? []
    }

    var standaloneDownFlags: CGEventFlags {
        standaloneInfo?.downFlags ?? []
    }

    var isValid: Bool {
        guard (keyCode < 128 || keyCode == 176), keyCode != 57 else { return false }
        guard modifiers.isSubset(of: Self.allowedModifierMask) else { return false }
        if isStandaloneModifier {
            return modifiers.isEmpty
        }
        return !modifiers.isEmpty || Self.safeBareSpecialKeys.contains(keyCode)
    }

    static func standaloneLogicalFlag(for keyCode: CGKeyCode) -> CGEventFlags? {
        standaloneModifiers.first { $0.keyCode == keyCode }?.logicalFlag
    }

    struct EventStep: Equatable {
        let keyCode: CGKeyCode
        let isDown: Bool
        let flags: CGEventFlags
        let isModifier: Bool
    }

    var chordSteps: [EventStep] {
        guard isValid else { return [] }
        if let info = standaloneInfo {
            return [
                EventStep(keyCode: info.keyCode, isDown: true, flags: info.downFlags, isModifier: true),
                EventStep(keyCode: info.keyCode, isDown: false, flags: [], isModifier: true)
            ]
        }
        let activeChord = Self.chordModifierOrder.filter { modifiers.contains($0.1) }
        var held: CGEventFlags = []
        var steps: [EventStep] = []
        for (modKey, flag) in activeChord {
            held.insert(flag)
            steps.append(EventStep(keyCode: modKey, isDown: true, flags: held, isModifier: true))
        }
        steps.append(EventStep(keyCode: keyCode, isDown: true, flags: modifiers, isModifier: false))
        steps.append(EventStep(keyCode: keyCode, isDown: false, flags: modifiers, isModifier: false))
        for (modKey, flag) in activeChord.reversed() {
            held.remove(flag)
            steps.append(EventStep(keyCode: modKey, isDown: false, flags: held, isModifier: true))
        }
        return steps
    }

    var displayString: String {
        if let info = standaloneInfo {
            return info.label
        }
        var prefix = ""
        if modifiers.contains(.maskControl) { prefix += "⌃" }
        if modifiers.contains(.maskAlternate) { prefix += "⌥" }
        if modifiers.contains(.maskShift) { prefix += "⇧" }
        if modifiers.contains(.maskCommand) { prefix += "⌘" }
        return prefix + Self.keyName(for: keyCode)
    }

    private static func keyName(for keyCode: CGKeyCode) -> String {
        let named: [CGKeyCode: String] = [
            36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "Esc",
            64: "F17", 71: "Clear", 76: "⌤", 79: "F18", 80: "F19", 90: "F20",
            96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9",
            103: "F11", 105: "F13", 106: "F16", 107: "F14", 109: "F10",
            111: "F12", 113: "F15", 114: "Help", 115: "Home", 116: "PgUp",
            117: "⌦", 118: "F4", 119: "End", 120: "F2", 121: "PgDn",
            122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑", 176: "F5(听写)"
        ]
        if let label = named[keyCode] { return label }
        if let input = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let raw = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) {
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
            if let bytes = CFDataGetBytePtr(data) {
                let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
                var deadKeyState: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 8)
                let status = UCKeyTranslate(
                    layout,
                    keyCode,
                    UInt16(kUCKeyActionDisplay),
                    0,
                    UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysMask),
                    &deadKeyState,
                    chars.count,
                    &length,
                    &chars
                )
                if status == noErr, length > 0 {
                    return String(utf16CodeUnits: chars, count: length).uppercased()
                }
            }
        }
        return "Key(\(keyCode))"
    }

    static func load(from defaults: UserDefaults = .standard) -> CustomShortcut {
        guard let data = defaults.data(forKey: customShortcutDefaultsKey),
              let decoded = try? JSONDecoder().decode(CustomShortcut.self, from: data),
              decoded.isValid else {
            return .codexDefault
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: customShortcutDefaultsKey)
        }
    }
}

private enum VoiceTrigger: Equatable {
    case doubaoFn
    case wetypeControl
    case chatterflyOption
    case chatterflyRightOption
    case appleDictation
    case custom(CustomShortcut)

    init?(builtInRawValue: String) {
        switch builtInRawValue {
        case "doubao-fn": self = .doubaoFn
        case "wetype-control": self = .wetypeControl
        case "chatterfly-option": self = .chatterflyOption
        case "chatterfly-right-option": self = .chatterflyRightOption
        case "apple-dictation": self = .appleDictation
        default: return nil
        }
    }

    var rawValue: String {
        switch self {
        case .doubaoFn: return "doubao-fn"
        case .wetypeControl: return "wetype-control"
        case .chatterflyOption: return "chatterfly-option"
        case .chatterflyRightOption: return "chatterfly-right-option"
        case .appleDictation: return "apple-dictation"
        case .custom(let shortcut): return "custom(\(shortcut.displayString))"
        }
    }

    var displayName: String {
        switch self {
        case .doubaoFn: return "豆包输入法 (Fn)"
        case .wetypeControl: return "微信输入法 (Control)"
        case .chatterflyOption: return "Chatterfly (左 Option)"
        case .chatterflyRightOption: return "Chatterfly (右 Option)"
        case .appleDictation: return "Apple 听写 (F5)"
        case .custom(let shortcut): return "自定义 (\(shortcut.displayString))"
        }
    }

    var virtualKey: CGKeyCode {
        switch self {
        case .doubaoFn: return 63
        case .wetypeControl: return 59
        case .chatterflyOption: return 58
        case .chatterflyRightOption: return 61
        case .appleDictation: return 176
        case .custom(let shortcut): return shortcut.keyCode
        }
    }

    var isModifierKey: Bool {
        switch self {
        case .appleDictation:
            return false
        case .doubaoFn, .wetypeControl, .chatterflyOption, .chatterflyRightOption:
            return true
        case .custom(let shortcut):
            return shortcut.isStandaloneModifier
        }
    }

    var chordShortcut: CustomShortcut? {
        if case .custom(let shortcut) = self, !shortcut.isStandaloneModifier {
            return shortcut
        }
        return nil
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
        case .custom(let shortcut):
            return shortcut.standaloneDownFlags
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
        case .custom(let shortcut):
            return shortcut.standaloneLogicalFlag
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
        case .custom(let shortcut):
            return keyCode == shortcut.keyCode
        }
    }

    func matchesPhysicalKeyDown(_ keyCode: CGKeyCode, activeMods: CGEventFlags) -> Bool {
        guard !isModifierKey, matchesPhysicalKeyCode(keyCode) else { return false }
        let normalizedMods = activeMods.subtracting(.maskSecondaryFn)
        if let chord = chordShortcut {
            return normalizedMods == chord.modifiers
        }
        return normalizedMods.isEmpty
    }
}

private enum TriggerSelection: String {
    case auto = "auto"
    case doubaoFn = "doubao-fn"
    case wetypeControl = "wetype-control"
    case chatterflyOption = "chatterfly-option"
    case chatterflyRightOption = "chatterfly-right-option"
    case appleDictation = "apple-dictation"
    case custom = "custom"

    func fixedTrigger(customShortcut: CustomShortcut) -> VoiceTrigger? {
        switch self {
        case .auto: return nil
        case .doubaoFn: return .doubaoFn
        case .wetypeControl: return .wetypeControl
        case .chatterflyOption: return .chatterflyOption
        case .chatterflyRightOption: return .chatterflyRightOption
        case .appleDictation: return .appleDictation
        case .custom: return .custom(customShortcut)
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
    AXUIElementSetMessagingTimeout(systemWide, axMessagingTimeoutSec)
    var focusedObj: CFTypeRef?
    let focusedErr = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj)
    guard focusedErr == .success, let focusedObj = focusedObj else {
        return nil
    }
    guard CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
        return nil
    }
    let focusedElement = unsafeBitCast(focusedObj, to: AXUIElement.self)
    AXUIElementSetMessagingTimeout(focusedElement, axMessagingTimeoutSec)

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
private var syntheticEventVersion: UInt64 = 0
private var lastSyntheticKeyEndMonotonicMs: Int64 = 0

private func beginSyntheticKeyEvent() {
    syntheticKeyWindowLock.lock()
    syntheticKeyInFlightCount += 1
    syntheticEventVersion &+= 1
    syntheticKeyWindowLock.unlock()
}

private func endSyntheticKeyEvent(cooldownSec: Double = 0.15) {
    syntheticKeyWindowLock.lock()
    syntheticKeyInFlightCount = max(0, syntheticKeyInFlightCount - 1)
    syntheticKeyIgnoreUntil = max(syntheticKeyIgnoreUntil, CFAbsoluteTimeGetCurrent() + cooldownSec)
    syntheticEventVersion &+= 1
    lastSyntheticKeyEndMonotonicMs = monotonicTimeMs()
    syntheticKeyWindowLock.unlock()
}

private func syntheticEventWindowState() -> (active: Bool, version: UInt64, lastEndMs: Int64) {
    syntheticKeyWindowLock.lock()
    let active = syntheticKeyInFlightCount > 0 || CFAbsoluteTimeGetCurrent() < syntheticKeyIgnoreUntil
    let version = syntheticEventVersion
    let lastEndMs = lastSyntheticKeyEndMonotonicMs
    syntheticKeyWindowLock.unlock()
    return (active, version, lastEndMs)
}

private func isInSyntheticKeyEventWindow() -> Bool {
    syntheticEventWindowState().active
}

private func buildKeyTapEvents(source: CGEventSource, virtualKey: CGKeyCode, flags: CGEventFlags = []) -> [CGEvent]? {
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
        return nil
    }
    down.flags = flags
    down.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
    up.flags = flags
    up.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
    return [down, up]
}

private func buildChordEvents(source: CGEventSource, shortcut: CustomShortcut) -> [CGEvent]? {
    let steps = shortcut.chordSteps
    guard !steps.isEmpty else { return nil }
    var events: [CGEvent] = []
    events.reserveCapacity(steps.count)
    for step in steps {
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: step.keyCode, keyDown: step.isDown) else {
            return nil
        }
        if step.isModifier {
            ev.type = .flagsChanged
        }
        ev.flags = step.flags
        ev.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        events.append(ev)
    }
    return events
}

private func sendKeyTap(source: CGEventSource, virtualKey: CGKeyCode, holdUs: useconds_t = 15_000) {
    guard let events = buildKeyTapEvents(source: source, virtualKey: virtualKey) else { return }
    events[0].post(tap: .cghidEventTap)
    usleep(holdUs)
    events[1].post(tap: .cghidEventTap)
}

private func sendModifierTap(_ trigger: VoiceTrigger, synchronous: Bool = false, wakeMode: IMEWakeMode = .none) {
    let work = {
        guard !isSecureInputActive() else {
            log("EVENT: Blocked synthetic \(trigger.rawValue) while Secure Event Input is active")
            DispatchQueue.main.async { controller.recordSecureInputBlock() }
            return
        }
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
        if let chord = trigger.chordShortcut {
            let heldPhysicalMods = CGEventSource.flagsState(.combinedSessionState)
                .intersection(CustomShortcut.allowedModifierMask.union(.maskSecondaryFn))
            guard heldPhysicalMods.isEmpty else {
                log("EVENT: Skipping synthetic chord \(trigger.rawValue) because physical modifiers are held")
                return
            }
            guard let events = buildChordEvents(source: source, shortcut: chord) else {
                log("ERROR: Failed to construct chord CGEvents for \(trigger.rawValue)")
                return
            }
            for (idx, event) in events.enumerated() {
                event.post(tap: .cghidEventTap)
                if idx + 1 < events.count {
                    usleep(12_000)
                }
            }
        } else if trigger.isModifierKey {
            let currentFlags = CGEventSource.flagsState(.combinedSessionState)
            let downFlags = currentFlags.union(trigger.downFlags)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: trigger.virtualKey, keyDown: false) else {
                log("ERROR: Failed to construct modifier CGEvents for \(trigger.rawValue)")
                return
            }
            down.type = .flagsChanged
            down.flags = downFlags
            down.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            down.post(tap: .cghidEventTap)
            usleep(65_000)
            up.type = .flagsChanged
            up.flags = CGEventSource.flagsState(.combinedSessionState).subtracting(trigger.downFlags)
            up.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            up.post(tap: .cghidEventTap)
        } else {
            guard let events = buildKeyTapEvents(source: source, virtualKey: trigger.virtualKey) else {
                log("ERROR: Failed to construct key CGEvents for \(trigger.rawValue)")
                return
            }
            events[0].post(tap: .cghidEventTap)
            usleep(30_000)
            events[1].post(tap: .cghidEventTap)
        }
    }
    if synchronous {
        keyEventQueue.sync(execute: work)
    } else {
        keyEventQueue.async(execute: work)
    }
}

private func sendShortcutCommand(
    shortcut: CustomShortcut,
    label: String,
    synchronous: Bool = false,
    isStillValid: (() -> Bool)? = nil
) {
    let work = {
        guard isStillValid?() ?? true else {
            log("EVENT: Stale \(label) cancelled before dispatch")
            return
        }
        guard !isSecureInputActive() else {
            log("EVENT: Blocked synthetic \(label) while Secure Event Input is active")
            DispatchQueue.main.async { controller.recordSecureInputBlock() }
            return
        }
        beginSyntheticKeyEvent()
        defer { endSyntheticKeyEvent() }
        guard canPostSyntheticEvents() else {
            log("ERROR: Synthetic event permission unavailable for \(label)")
            return
        }
        guard let source = CGEventSource(stateID: .privateState) else {
            log("ERROR: Failed to create CGEventSource for \(label)")
            return
        }
        guard let events = buildChordEvents(source: source, shortcut: shortcut) else {
            log("ERROR: Failed to construct CGEvents for \(label)")
            return
        }
        for (idx, event) in events.enumerated() {
            event.post(tap: .cghidEventTap)
            if idx + 1 < events.count {
                usleep(12_000)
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
    sendShortcutCommand(
        shortcut: CustomShortcut(keyCode: 9, modifiers: .maskCommand),
        label: "Cmd+V",
        synchronous: synchronous,
        isStillValid: isStillValid
    )
}

private func sendUndoShortcut(synchronous: Bool = false, isStillValid: (() -> Bool)? = nil) {
    sendShortcutCommand(
        shortcut: CustomShortcut(keyCode: 6, modifiers: .maskCommand),
        label: "Cmd+Z",
        synchronous: synchronous,
        isStillValid: isStillValid
    )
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
        guard !isSecureInputActive() else {
            log("EVENT: Blocked synthetic Return while Secure Event Input is active")
            DispatchQueue.main.async { controller.recordSecureInputBlock() }
            return
        }
        beginSyntheticKeyEvent()
        defer { endSyntheticKeyEvent() }
        guard canPostSyntheticEvents() else {
            log("ERROR: Synthetic event permission unavailable for Return key")
            return
        }
        guard let source = CGEventSource(stateID: .privateState) else {
            log("ERROR: Failed to create CGEventSource for Return key")
            return
        }
        guard let events = buildKeyTapEvents(source: source, virtualKey: 36) else {
            log("ERROR: Failed to construct Return CGEvents")
            return
        }
        events[0].post(tap: .cghidEventTap)
        usleep(20_000)
        events[1].post(tap: .cghidEventTap)
    }
    if synchronous {
        keyEventQueue.sync(execute: work)
    } else {
        keyEventQueue.async(execute: work)
    }
}

private final class HotkeyController {
    var settleMs: Int = 280
    var maxWaitMs: Int = 8000
    var sessionTimeoutSec: Int = 180
    private let debounceMs: Int64 = 150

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

    var customShortcut: CustomShortcut = CustomShortcut.load() {
        didSet {
            customShortcut.save()
            log("CUSTOM SHORTCUT CHANGED: \(customShortcut.displayString)")
            onStateChanged?()
        }
    }

    var isPaused: Bool = UserDefaults.standard.bool(forKey: pausedDefaultsKey) {
        didSet {
            guard oldValue != isPaused else { return }
            UserDefaults.standard.set(isPaused, forKey: pausedDefaultsKey)
            log("STATE: Interception \(isPaused ? "paused" : "resumed")")
            if isPaused {
                resetDictationState(reason: "paused")
                cancelPendingMouseMultiTap(reason: "paused")
            }
            applyPauseState?()
            onStateChanged?()
        }
    }

    var isMenuOpen: Bool = false {
        didSet {
            if isMenuOpen {
                cancelPendingMouseMultiTap(reason: "menu opened")
            }
        }
    }

    var isRecordingShortcut: Bool = false {
        didSet {
            if isRecordingShortcut {
                cancelPendingMouseMultiTap(reason: "shortcut recorder opened")
            }
        }
    }

    var isScreenLocked: Bool = false {
        didSet {
            if isScreenLocked {
                resetDictationState(reason: "screen locked")
                cancelPendingMouseMultiTap(reason: "screen locked")
            }
        }
    }

    var isSessionInactive: Bool = false {
        didSet {
            if isSessionInactive {
                resetDictationState(reason: "session inactive")
                cancelPendingMouseMultiTap(reason: "session inactive")
            }
        }
    }

    private(set) var secureInputBlockCount: Int = 0
    private(set) var userActivityCancelCount: Int = 0
    private(set) var coreAudioRestartCount: Int = 0

    func recordSecureInputBlock() {
        secureInputBlockCount += 1
    }

    func recordCoreAudioRestart() {
        coreAudioRestartCount += 1
    }

    private(set) var lastMatchedTrigger: VoiceTrigger = {
        if let raw = UserDefaults.standard.string(forKey: lastMatchedTriggerDefaultsKey),
           let saved = VoiceTrigger(builtInRawValue: raw) {
            return saved
        }
        return .doubaoFn
    }() {
        didSet {
            UserDefaults.standard.set(lastMatchedTrigger.rawValue, forKey: lastMatchedTriggerDefaultsKey)
        }
    }

    var effectiveTrigger: VoiceTrigger {
        if let fixed = triggerSelection.fixedTrigger(customShortcut: customShortcut) {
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
        activeTrigger ?? triggerSelection.fixedTrigger(customShortcut: customShortcut) ?? lastMatchedTrigger
    }

    var isUSBDeviceConnected: Bool = false {
        didSet { onStateChanged?() }
    }
    var isBluetoothConnected: Bool = false {
        didSet { onStateChanged?() }
    }
    var isDeviceConnected: Bool {
        isUSBDeviceConnected || isBluetoothConnected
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
    var usbDeviceName: String = "Insta360 Mic Air RX"
    var connectedDeviceName: String {
        if isUSBDeviceConnected {
            return usbDeviceName
        }
        if isBluetoothConnected {
            return btManager.connectedDisplayName
        }
        return "Insta360 Mic Air"
    }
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
    var applyPauseState: (() -> Void)?

    private var activeTrigger: VoiceTrigger?
    private var lastPressMonotonicMs: Int64 = -10_000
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
    private var mouseMultiTap = MultiTapRecognizer()
    private var mouseMultiTapWorkItem: DispatchWorkItem?
    private var mouseMultiTapStartPID: pid_t = 0
    private var mouseMultiTapActivityGuard: UserActivityGuard?

    private var isInteractionBlocked: Bool {
        isPaused || isMenuOpen || isRecordingShortcut || isScreenLocked || isSessionInactive
    }

    func cancelPendingMouseMultiTap(reason: String? = nil) {
        let hadPending = mouseMultiTap.deadlineMs != nil || mouseMultiTapWorkItem != nil
        mouseMultiTapWorkItem?.cancel()
        mouseMultiTapWorkItem = nil
        mouseMultiTap.interrupt(at: monotonicTimeMs())
        mouseMultiTapStartPID = 0
        mouseMultiTapActivityGuard = nil
        if hadPending, let reason = reason {
            log("MOUSE MULTI-TAP: Cancelled (\(reason))")
        }
    }

    func handleMouseMultiTapEdge(pressed: Bool, at eventTimeMs: Int64) {
        guard !isInteractionBlocked else {
            cancelPendingMouseMultiTap(reason: "interaction blocked")
            return
        }
        let nowMs = monotonicTimeMs()
        let timestampMs = abs(nowMs - eventTimeMs) < 500 ? eventTimeMs : nowMs
        if abs(nowMs - eventTimeMs) >= 500 {
            cancelPendingMouseMultiTap(reason: "stale mouse event timestamp")
            return
        }

        let isFirstEdge = mouseMultiTap.deadlineMs == nil && !mouseMultiTap.isBlocked(at: timestampMs)
        if pressed && isFirstEdge {
            mouseMultiTapStartPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            mouseMultiTapActivityGuard = UserActivityGuard(pointerStamp: currentUserPointerStamp())
        } else if mouseMultiTapStartPID != 0 {
            let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            if currentPID != mouseMultiTapStartPID {
                cancelPendingMouseMultiTap(reason: "frontmost app changed")
                return
            }
            if var guardState = mouseMultiTapActivityGuard {
                let synth = syntheticEventWindowState()
                if let intervention = guardState.detectIntervention(
                    pointerStamp: currentUserPointerStamp(),
                    keyboardStamp: currentUserKeyboardStamp(),
                    syntheticActive: synth.active,
                    syntheticVersion: synth.version
                ) {
                    mouseMultiTapActivityGuard = guardState
                    userActivityCancelCount += 1
                    cancelPendingMouseMultiTap(reason: intervention)
                    return
                }
                mouseMultiTapActivityGuard = guardState
            }
        }

        mouseMultiTapWorkItem?.cancel()
        mouseMultiTapWorkItem = nil
        mouseMultiTap.update(pressed: pressed, at: timestampMs)

        guard let deadlineMs = mouseMultiTap.deadlineMs else {
            mouseMultiTapStartPID = 0
            mouseMultiTapActivityGuard = nil
            return
        }

        let delayMs = max(1, Int(deadlineMs + 18 - monotonicTimeMs()))
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.mouseMultiTapWorkItem = nil
            guard !self.isInteractionBlocked else {
                self.cancelPendingMouseMultiTap(reason: "interaction blocked at resolve")
                return
            }
            let resolveNowMs = monotonicTimeMs()
            if self.mouseMultiTapStartPID != 0 {
                let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                if currentPID != self.mouseMultiTapStartPID {
                    self.cancelPendingMouseMultiTap(reason: "frontmost app changed before resolve")
                    return
                }
            }
            if var guardState = self.mouseMultiTapActivityGuard {
                let synth = syntheticEventWindowState()
                if let intervention = guardState.detectIntervention(
                    pointerStamp: currentUserPointerStamp(),
                    keyboardStamp: currentUserKeyboardStamp(),
                    syntheticActive: synth.active,
                    syntheticVersion: synth.version
                ) {
                    self.mouseMultiTapActivityGuard = guardState
                    self.userActivityCancelCount += 1
                    self.cancelPendingMouseMultiTap(reason: "\(intervention) before resolve")
                    return
                }
                self.mouseMultiTapActivityGuard = guardState
            }
            let action = self.mouseMultiTap.resolve(at: resolveNowMs)
            self.mouseMultiTapStartPID = 0
            self.mouseMultiTapActivityGuard = nil
            guard let action = action else { return }
            switch action {
            case .single:
                self.handleVoicePress(from: .mouse, eventTimeMs: resolveNowMs)
            case .double:
                self.handleManualSendShortcut(source: "mouse-double-tap")
            case .triple:
                self.handleManualUndoShortcut(source: "mouse-triple-tap")
            }
        }
        mouseMultiTapWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: item)
    }

    private func handleManualSendShortcut(source: String) {
        guard !isInteractionBlocked else { return }
        guard !isSecureInputActive() else {
            recordSecureInputBlock()
            log("EVENT: Manual send blocked by Secure Event Input (source=\(source))")
            return
        }
        cancelPendingAutoSend(reason: "manual send (\(source))")
        let snap = readFocusedTextSnapshot()
        if snap?.isEmptyTextInput == true {
            log("EVENT: Manual send skipped on empty input (source=\(source))")
            return
        }
        log("EVENT: Manual send (source=\(source), ax=\(snap?.lengthDesc ?? "unavailable")) -> sending Return")
        sendReturnWithVerify(snapshotAtSend: snap)
    }

    private func handleManualUndoShortcut(source: String) {
        guard !isInteractionBlocked else { return }
        guard !isSecureInputActive() else {
            recordSecureInputBlock()
            log("EVENT: Manual undo blocked by Secure Event Input (source=\(source))")
            return
        }
        cancelPendingAutoSend(reason: "manual undo (\(source))")
        log("EVENT: Manual undo (source=\(source)) -> sending Cmd+Z")
        sendUndoShortcut()
    }

    func diagnosticSummary() -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osString = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        let inputMonGranted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        let stateDesc = isPaused ? "paused" : (isDictating ? "dictating" : (isMicAudioActive ? "mic-active" : "idle"))
        let devDesc: String
        if isUSBDeviceConnected {
            devDesc = "usb-rx (\(usbDeviceName))"
        } else if isBluetoothConnected {
            devDesc = "bt-direct (\(btManager.diagnosticBrief))"
        } else {
            devDesc = "disconnected"
        }
        let lines = [
            "MicAirHotkey v6 · macOS \(osString) (\(arch))",
            "State: \(stateDesc) | Device: \(devDesc) (HID seized: \(isHIDSeized ? "yes" : "no"))",
            "BT Direct: enabled=\(btManager.isEnabled ? "yes" : "no"), state=\(btManager.stateDescription), bridge=\(btManager.audioBridgeSummary)",
            "Modes: mic=\(PressSource.mic.mode().rawValue), mouse=\(PressSource.mouse.mode().rawValue) (btn=\(mouseButton), multi-tap=\(mouseMultiTapEnabled ? "on" : "off"))",
            "Trigger: selection=\(triggerSelection.rawValue), effective=\(effectiveTrigger.rawValue), custom=\(customShortcut.displayString)",
            "Permissions: AX=\(AXIsProcessTrusted() ? "yes" : "no"), PostEvent=\(canPostSyntheticEvents() ? "yes" : "no"), InputMonitoring=\(inputMonGranted ? "yes" : "no")",
            "Counters: audioRestarts=\(coreAudioRestartCount), secureBlocks=\(secureInputBlockCount), userCancels=\(userActivityCancelCount), btButtons=\(btManager.btButtonCount)"
        ]
        return lines.joined(separator: "\n")
    }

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
        guard !isInteractionBlocked else { return }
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

    func handleVoicePress(from source: PressSource, eventTimeMs: Int64? = nil) {
        let mode = source.mode()
        let sourceName = source == .mic ? "mic" : "mouse"
        guard !isInteractionBlocked else {
            log("EVENT: Press ignored while inactive/paused/menu/locked (source=\(sourceName))")
            return
        }
        let nowMs = monotonicTimeMs()
        let pressMs: Int64
        if let eventTimeMs = eventTimeMs {
            if abs(nowMs - eventTimeMs) > 500 {
                log("EVENT: Stale press timestamp ignored (source=\(sourceName), drift=\(nowMs - eventTimeMs)ms)")
                return
            }
            pressMs = eventTimeMs
        } else {
            pressMs = nowMs
        }
        let elapsedMs = pressMs - lastPressMonotonicMs
        if elapsedMs < 0 || elapsedMs < debounceMs {
            log("EVENT: Press ignored by monotonic debounce (source=\(sourceName), elapsed=\(elapsedMs)ms < \(debounceMs)ms)")
            return
        }
        lastPressMonotonicMs = pressMs
        let now = Date()

        if isSecureInputActive() {
            recordSecureInputBlock()
            cancelPendingAutoSend(reason: "secure event input active")
            if isDictating {
                resetDictationState(reason: "secure event input active")
            }
            log("EVENT: Press blocked while Secure Event Input is active (source=\(sourceName))")
            return
        }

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
            if trigger.chordShortcut != nil {
                let heldMods = CGEventSource.flagsState(.combinedSessionState)
                    .intersection(CustomShortcut.allowedModifierMask.union(.maskSecondaryFn))
                if !heldMods.isEmpty {
                    log("EVENT: Start ignored because physical modifiers are held for chord trigger \(trigger.rawValue)")
                    return
                }
            }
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
            let isQuickSendExistingText: Bool
            if !wasStartedByKeyboard,
               speechSec <= 2.5,
               let startSnap = startSnapshot,
               let stopSnap = stopSnapshot,
               startSnap.isTextInputRole,
               !startSnap.isEmptyTextInput,
               stopSnap.isSameFocus(as: startSnap),
               stopSnap == startSnap {
                isQuickSendExistingText = true
                log("EVENT: Quick double-press on existing text (speech=\(String(format: "%.1f", speechSec))s, ax=\(stopSnap.lengthDesc)) -> allowing auto-send")
            } else {
                isQuickSendExistingText = false
            }
            log("EVENT: Stop dictation (source=\(sourceName), trigger=\(trigger.rawValue)\(originDesc)) -> sending tap (speech=\(String(format: "%.1f", speechSec))s, ax=\(stopSnapshot?.lengthDesc ?? "unavailable"))")
            sendModifierTap(trigger)
            startAutoSendWatcher(
                stopTime: stopTime,
                speechSec: speechSec,
                stopFrontAppPID: stopFrontAppPID,
                stopSnapshot: stopSnapshot,
                baselineSnapshot: startSnapshot,
                treatExistingTextAsReady: isQuickSendExistingText,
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
            if isSecureInputActive() {
                self.clipboardOnlyTimer?.cancel()
                self.clipboardOnlyTimer = nil
                self.recordSecureInputBlock()
                log("EVENT: Secure Event Input active during clipboard fallback -> cancel paste")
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
        let initialPointerStamp = currentUserPointerStamp()
        let initialKeyboardStamp = currentUserKeyboardStamp()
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
                if self.isInteractionBlocked {
                    log("EVENT: Interaction blocked during fallback -> cancel auto-send")
                    return
                }
                if isSecureInputActive() {
                    self.recordSecureInputBlock()
                    log("EVENT: Secure Event Input active during fallback -> cancel auto-send")
                    return
                }
                if currentUserPointerStamp() != initialPointerStamp {
                    self.userActivityCancelCount += 1
                    log("EVENT: User pointer/scroll activity during fallback -> cancel auto-send")
                    return
                }
                if physicalEventTapActive {
                    if currentUserKeyboardStamp() != initialKeyboardStamp {
                        self.userActivityCancelCount += 1
                        log("EVENT: User keyboard activity during fallback -> cancel auto-send")
                        return
                    }
                } else {
                    let synth = syntheticEventWindowState()
                    if !synth.active, synth.lastEndMs > 0 {
                        let elapsedSinceSynthSec = Double(monotonicTimeMs() - synth.lastEndMs) / 1000.0
                        let keyAgeSec = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
                        if elapsedSinceSynthSec > 0.25 && keyAgeSec < elapsedSinceSynthSec - 0.15 {
                            self.userActivityCancelCount += 1
                            log("EVENT: User keyboard activity during fallback -> cancel auto-send")
                            return
                        }
                    }
                }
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
        let preStopAddedChars = max(0, (initialStopSnap.textLength ?? 0) - (baselineSnapshot?.textLength ?? initialStopSnap.textLength ?? 0))
        let axFallbackMs: Int
        if alreadyUpdatedBeforeStop {
            if speechSec >= 5.0 && preStopAddedChars <= 8 {
                axFallbackMs = min(maxWaitMs, 900)
            } else {
                axFallbackMs = min(maxWaitMs, max(settleMs + 220, 500))
            }
        } else {
            axFallbackMs = min(maxWaitMs, max(4500, Int(speechSec * 450.0) + 2500))
        }
        let settleThresholdMs = settleMs
        let startSnapAtStart = baselineMatchesStop ? baselineSnapshot : nil
        var lastObservedSnapshot = initialStopSnap
        var lastChangeTime = stopTime
        var sawPostStopChange = false
        var didApplyClipboardFallback = false
        var clipboardFallbackAtMs: Int = 0
        var focusUnavailableTicks = 0
        var didLogTransientEmptyWait = false
        var activityGuard = UserActivityGuard(pointerStamp: initialPointerStamp)

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.sendGeneration == watcherGeneration else { return }
            let tickNow = Date()
            let elapsedSinceStopMs = Int(tickNow.timeIntervalSince(stopTime) * 1000.0)

            if self.isInteractionBlocked {
                self.cancelPendingAutoSend(reason: "interaction blocked while waiting")
                return
            }
            if isSecureInputActive() {
                self.recordSecureInputBlock()
                self.cancelPendingAutoSend(reason: "secure event input active while waiting")
                log("EVENT: Secure Event Input active while waiting -> cancel auto-send")
                return
            }
            let synth = syntheticEventWindowState()
            if let intervention = activityGuard.detectIntervention(
                pointerStamp: currentUserPointerStamp(),
                keyboardStamp: currentUserKeyboardStamp(),
                syntheticActive: synth.active,
                syntheticVersion: synth.version
            ) {
                self.userActivityCancelCount += 1
                self.cancelPendingAutoSend(reason: "user \(intervention) while waiting")
                log("EVENT: User \(intervention) detected while waiting -> cancel auto-send")
                return
            }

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
               (!sawPostStopChange || (lastObservedSnapshot.isEmptyTextInput && !initialStopSnap.isEmptyTextInput)),
               !alreadyUpdatedBeforeStop || lastObservedSnapshot.isEmptyTextInput,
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
                if snapshotAtSend.isEmptyTextInput {
                    if !initialStopSnap.isEmptyTextInput && elapsedSinceStopMs < fallbackDeadlineMs {
                        if !didLogTransientEmptyWait {
                            didLogTransientEmptyWait = true
                            log("EVENT: Input transiently empty after stop (waiting up to \(fallbackDeadlineMs)ms for IME commit)")
                        }
                        return
                    }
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
private var mouseMultiTapEnabled: Bool = UserDefaults.standard.bool(forKey: mouseMultiTapDefaultsKey)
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
    guard !controller.isPaused, [3, 4].contains(mouseButton), AXIsProcessTrusted() else { return }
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
            let rawTs = event.timestamp
            let eventTimeMs = rawTs != 0 ? Int64(rawTs / 1_000_000) : monotonicTimeMs()
            if type == .otherMouseDown {
                capturedButton = number
                DispatchQueue.main.async {
                    if mouseMultiTapEnabled {
                        controller.handleMouseMultiTapEdge(pressed: true, at: eventTimeMs)
                    } else {
                        log("MOUSE: button \(number) pressed")
                        controller.handleVoicePress(from: .mouse, eventTimeMs: eventTimeMs)
                    }
                }
                return nil
            }
            guard capturedButton == number else { return Unmanaged.passUnretained(event) }
            if type == .otherMouseUp {
                capturedButton = nil
                if mouseMultiTapEnabled {
                    DispatchQueue.main.async {
                        controller.handleMouseMultiTapEdge(pressed: false, at: eventTimeMs)
                    }
                }
            }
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
    log("MOUSE: listening for button \(mouseButton) (multi-tap=\(mouseMultiTapEnabled ? "on" : "off"))")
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
    physicalEventTapActive = false
    resetPendingKeyboardTrigger()

    let canListen = AXIsProcessTrusted() || IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    guard !controller.isPaused, canListen else { return }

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

            let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
            let isPhysicalHardwareEvent = (sourcePID == 0)

            switch type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
                if isPhysicalHardwareEvent && type != .otherMouseDown {
                    physicalPointerEventCounter &+= 1
                }
                if pendingModifierTrigger != nil {
                    pendingModifierInvalidated = true
                }
            case .keyDown:
                if isPhysicalHardwareEvent {
                    physicalKeyboardEventCounter &+= 1
                }
                if pendingModifierTrigger != nil {
                    pendingModifierInvalidated = true
                    return Unmanaged.passUnretained(event)
                }
                guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else {
                    return Unmanaged.passUnretained(event)
                }
                let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
                let watchedTrigger = controller.cachedKeyboardTrigger
                let activeMods = event.flags.intersection(significantModifierFlags)
                if watchedTrigger.matchesPhysicalKeyDown(keyCode, activeMods: activeMods) {
                    let pressedAt = Date()
                    DispatchQueue.main.async {
                        controller.handleKeyboardTriggerTap(watchedTrigger, pressedAt: pressedAt)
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
    physicalEventTapActive = true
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
    controller.usbDeviceName = name
    controller.isUSBDeviceConnected = !matchedHIDDevices.isEmpty
    btManager.handleUSBDevicePresenceChanged(connected: true)
    log("DEVICE CONNECTED: \(name) (matched=\(matchedHIDDevices.count), VID=0x\(String(targetVendorID, radix: 16)), PID=0x\(String(targetProductID, radix: 16)))")
}

private let onDeviceRemoved: IOHIDDeviceCallback = { _, _, _, device in
    let name = deviceName(device)
    matchedHIDDevices.remove(hidDeviceToken(device))
    let stillConnected = !matchedHIDDevices.isEmpty
    controller.isUSBDeviceConnected = stillConnected
    log("DEVICE DISCONNECTED: \(name) (remaining=\(matchedHIDDevices.count))")
    if !stillConnected {
        if !controller.isBluetoothConnected, controller.isDictating || controller.hasPendingAutoSend {
            controller.resetDictationState(reason: "device disconnected")
        }
        btManager.handleUSBDevicePresenceChanged(connected: false)
    }
}

private let onInputValue: IOHIDValueCallback = { _, _, _, value in
    guard !controller.isPaused else { return }
    let element = IOHIDValueGetElement(value)
    let usagePage = IOHIDElementGetUsagePage(element)
    let usage = IOHIDElementGetUsage(element)
    let intValue = IOHIDValueGetIntegerValue(value)

    if usagePage == usagePageConsumer && usage == usageVolumeIncrement && intValue == 1 {
        let eventTimeMs = hostTimeToMonotonicMs(IOHIDValueGetTimeStamp(value))
        controller.handleVoicePress(from: .mic, eventTimeMs: eventTimeMs)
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

private func openHIDManagerForCurrentPauseState() {
    guard let manager = hidManager else { return }
    hidRetryTimer?.cancel()
    hidRetryTimer = nil

    if controller.isPaused {
        controller.isHIDSeized = false
        let observeRet = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if observeRet == kIOReturnSuccess {
            syncMatchedHIDDevices(from: manager)
            log("HID PAUSED: Opened in non-exclusive observe mode (kIOHIDOptionsTypeNone)")
        } else {
            let hexCode = String(format: "0x%08x", UInt32(bitPattern: observeRet))
            log("HID PAUSED OPEN ERROR: IOReturn=\(observeRet) (\(hexCode))")
        }
        return
    }

    let seizeRet = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
    if seizeRet == kIOReturnSuccess {
        controller.isHIDSeized = true
        syncMatchedHIDDevices(from: manager)
        log("HID OPEN: kIOReturnSuccess (exclusive seize mode active - Consumer Control intercepted)")
    } else {
        controller.isHIDSeized = false
        let hexCode = String(format: "0x%08x", UInt32(bitPattern: seizeRet))
        log("HID OPEN ERROR: Seize failed with IOReturn=\(seizeRet) (\(hexCode)). 请在「系统设置 → 隐私与安全性 → 输入监控」中允许 MicAirHotkey（如果未拦截成功，按键仍会触发系统音量+）。")
        let fallbackRet = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if fallbackRet == kIOReturnSuccess {
            syncMatchedHIDDevices(from: manager)
            log("HID OPEN FALLBACK: Opened in non-exclusive observe mode (kIOHIDOptionsTypeNone)")
        } else {
            let fallbackHex = String(format: "0x%08x", UInt32(bitPattern: fallbackRet))
            log("HID OPEN FALLBACK ERROR: IOReturn=\(fallbackRet) (\(fallbackHex))")
        }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3))
        timer.setEventHandler {
            guard !controller.isPaused, let currentManager = hidManager else { return }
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

private func syncMatchedHIDDevices(from manager: IOHIDManager) {
    if let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
        matchedHIDDevices = Set(devices.map { hidDeviceToken($0) })
        if let first = devices.first {
            controller.usbDeviceName = deviceName(first)
        }
        controller.isUSBDeviceConnected = !matchedHIDDevices.isEmpty
    } else {
        matchedHIDDevices.removeAll()
        controller.isUSBDeviceConnected = false
    }
    btManager.handleUSBDevicePresenceChanged(connected: controller.isUSBDeviceConnected)
}

private func applyHIDPauseState() {
    guard let manager = hidManager else { return }
    IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    openHIDManagerForCurrentPauseState()
}

private func setupHIDManager() {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    hidManager = manager
    let matching: [String: Any] = [
        kIOHIDVendorIDKey as String: targetVendorID,
        kIOHIDProductIDKey as String: targetProductID,
        kIOHIDPrimaryUsagePageKey as String: usagePageConsumer,
        kIOHIDPrimaryUsageKey as String: usageConsumerControl,
        kIOHIDTransportKey as String: "USB"
    ]
    IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
    IOHIDManagerSetInputValueMatchingMultiple(manager, [
        [
            kIOHIDElementUsagePageKey as String: usagePageConsumer,
            kIOHIDElementUsageKey as String: usageVolumeIncrement
        ]
    ] as CFArray)
    IOHIDManagerRegisterDeviceMatchingCallback(manager, onDeviceMatched, nil)
    IOHIDManagerRegisterDeviceRemovalCallback(manager, onDeviceRemoved, nil)
    IOHIDManagerRegisterInputValueCallback(manager, onInputValue, nil)
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

    openHIDManagerForCurrentPauseState()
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

private func deviceHasOutputChannels(_ deviceID: AudioDeviceID) -> Bool {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioDevicePropertyScopeOutput,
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

private func isBlackHole2chAudioDevice(_ deviceID: AudioDeviceID) -> Bool {
    let name = audioDeviceName(deviceID).lowercased()
    return name.contains("blackhole 2ch")
}

private func findBlackHole2chAudioDevice() -> AudioDeviceID? {
    allAudioDevices().first {
        isBlackHole2chAudioDevice($0) && deviceHasInputChannels($0) && deviceHasOutputChannels($0)
    }
}

private func isAnyOtherProcessRunningAudioInput() -> Bool {
    if #available(macOS 14.2, *) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return false
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var procs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &procs) == noErr else {
            return false
        }
        let selfPID = getpid()
        for proc in procs {
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var isRunning: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(proc, &runAddr, 0, nil, &runSize, &isRunning) == noErr,
                  isRunning != 0 else {
                continue
            }
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(proc, &pidAddr, 0, nil, &pidSize, &pid) == noErr,
               pid == selfPID {
                continue
            }
            var bundleAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var bundleCF: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(proc, &bundleAddr, 0, nil, &bundleSize, &bundleCF) == noErr,
               let bundleID = bundleCF?.takeRetainedValue() as String? {
                let lower = bundleID.lowercased()
                if lower.hasPrefix("com.apple.corespeech") || lower.hasPrefix("com.apple.siri") {
                    continue
                }
            }
            return true
        }
    }
    return false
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
    private var serviceRestartBlock: AudioObjectPropertyListenerBlock?
    private var processListBlock: AudioObjectPropertyListenerBlock?
    private var btInputPollTimer: DispatchSourceTimer?
    private var previousNonMicAirInputUID: String?
    private var wasMicAirAudioPresent: Bool = false
    private var didSwitchDefaultInput: Bool = false
    private var pendingDefaultSyncWorkItem: DispatchWorkItem?
    private var activeBridgeDeviceID: AudioDeviceID?

    var isBluetoothAudioBridgeActive: Bool {
        activeBridgeDeviceID != nil
    }

    func setBluetoothAudioBridgeDevice(_ deviceID: AudioDeviceID?) {
        guard activeBridgeDeviceID != deviceID else { return }
        activeBridgeDeviceID = deviceID
        rebindDeviceListeners()
        syncDefaultInputNow(force: deviceID != nil)
    }

    private func isManagedMicAirInput(_ deviceID: AudioDeviceID) -> Bool {
        if isMicAirAudioDevice(deviceID) { return true }
        if let bridgeID = activeBridgeDeviceID, deviceID == bridgeID { return true }
        return false
    }

    private func preferredMicAirInput(in allInputs: [AudioDeviceID]) -> AudioDeviceID? {
        if let usb = allInputs.first(where: { isMicAirAudioDevice($0) }) {
            return usb
        }
        if let bridgeID = activeBridgeDeviceID, allInputs.contains(bridgeID) {
            return bridgeID
        }
        return nil
    }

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
        removeSystemListeners()

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebindDeviceListeners()
        }
        systemChangeBlock = block

        let restartBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            log("AUDIO: coreaudiod restarted -> rebinding CoreAudio listeners")
            controller.recordCoreAudioRestart()
            self.start()
            btManager.handleCoreAudioRestart()
        }
        serviceRestartBlock = restartBlock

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

        var restartAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &restartAddr,
            DispatchQueue.main,
            restartBlock
        )

        if #available(macOS 14.2, *) {
            let procBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.updateMicActiveState()
            }
            processListBlock = procBlock
            var procAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &procAddr,
                DispatchQueue.main,
                procBlock
            )
        }

        rebindDeviceListeners()
    }

    private func removeSystemListeners() {
        btInputPollTimer?.cancel()
        btInputPollTimer = nil
        if #available(macOS 14.2, *), let procBlock = processListBlock {
            var procAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &procAddr,
                DispatchQueue.main,
                procBlock
            )
            processListBlock = nil
        }
        if let block = systemChangeBlock {
            var devicesAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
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
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultInputAddr,
                DispatchQueue.main,
                block
            )
            systemChangeBlock = nil
        }
        if let restartBlock = serviceRestartBlock {
            var restartAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyServiceRestarted,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &restartAddr,
                DispatchQueue.main,
                restartBlock
            )
            serviceRestartBlock = nil
        }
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
        // Skip DeviceIsRunningSomewhere on the active BT bridge device (BlackHole 2ch)
        // because MicAirHotkey itself drives its Output IOProc continuously.
        var targets = micAirInputs
        if let defaultID = defaultInputAudioDevice(),
           allInputs.contains(defaultID),
           defaultID != activeBridgeDeviceID,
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

        configureBTInputPollTimer()
        updateMicActiveState()
        scheduleSyncDefaultInput()
    }

    private func configureBTInputPollTimer() {
        btInputPollTimer?.cancel()
        btInputPollTimer = nil
        guard activeBridgeDeviceID != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            self?.updateMicActiveState()
        }
        btInputPollTimer = timer
        timer.resume()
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
        let micAirInput = preferredMicAirInput(in: allInputs)
        let currentDefault = defaultInputAudioDevice()

        guard autoDefaultInputEnabled else {
            wasMicAirAudioPresent = micAirInput != nil
            if let cur = currentDefault, !isManagedMicAirInput(cur), let uid = audioDeviceUID(cur) {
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
               let currentDefault, !isManagedMicAirInput(currentDefault),
               let uid = audioDeviceUID(currentDefault) {
                previousNonMicAirInputUID = uid
                didSwitchDefaultInput = false
            }
            if (newlyConnected || force), currentDefault != micAirID {
                let prevName: String
                if let cur = currentDefault, !isManagedMicAirInput(cur) {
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
        } else if let cur = currentDefault, !isManagedMicAirInput(cur), let uid = audioDeviceUID(cur) {
            previousNonMicAirInputUID = uid
        }
    }

    private func updateMicActiveState() {
        let watchedRunning = watchedDevices.contains { isAudioDeviceRunningSomewhere($0) }
        let btInputRunning = (activeBridgeDeviceID != nil) ? isAnyOtherProcessRunningAudioInput() : false
        controller.isMicAudioActive = watchedRunning || btInputRunning
    }

    func restorePreviousDefaultInputIfNeeded() {
        guard autoDefaultInputEnabled, wasMicAirAudioPresent, didSwitchDefaultInput else { return }
        let inputs = allAudioDevices().filter { deviceHasInputChannels($0) }
        let current = defaultInputAudioDevice()
        guard let current, isManagedMicAirInput(current) || isBlackHole2chAudioDevice(current) else { return }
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

// MARK: - Insta360 Mic Air Bluetooth Direct SPP + 48 kHz LC3 -> BlackHole 2ch Bridge

private let micAirRFCOMMChannelID: BluetoothRFCOMMChannelID = 11
private let micAirLC3DtUs: Int32 = 10_000
private let micAirLC3SampleRateHz: Int32 = 48_000
private let micAirLC3FrameBytes: Int = 120
private let micAirLC3FrameSamples: Int = 480
private let micAirAudioPacketSize: Int = 402
private let micAirHostCameraID: String = "Insta360 X5+123456"
private let micAirHostSNSuffix: String = "123456"

private func crc16X25(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt16 {
    var crc: UInt16 = 0xFFFF
    for byte in bytes {
        crc ^= UInt16(byte)
        for _ in 0..<8 {
            if (crc & 0x0001) != 0 {
                crc = (crc >> 1) ^ 0x8408
            } else {
                crc >>= 1
            }
        }
    }
    return crc ^ 0xFFFF
}

private func crc16X25(_ data: Data) -> UInt16 {
    data.withUnsafeBytes { raw in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
        return crc16X25(UnsafeBufferPointer(start: base, count: data.count))
    }
}

private func makeMicAirHostPacket(cmd: UInt8, payload: [UInt8]) -> [UInt8] {
    let len = UInt16(payload.count)
    // Host -> Mic Air sync header verified from Insta360 X5 firmware (instaAIP:0x13130):
    // 0xFE 0xEF 0xFD <cmd> 0xFF 0xFF <len_lo> <len_hi> <payload...>
    var packet: [UInt8] = [
        0xFE, 0xEF, 0xFD, cmd, 0xFF, 0xFF,
        UInt8(len & 0xFF), UInt8(len >> 8)
    ]
    packet.append(contentsOf: payload)
    return packet
}

private struct MicAirSPPFrame: Equatable {
    let proto: UInt8
    let cmd: UInt8
    let raw: Data
}

private struct MicAirSPPParser {
    private var buffer = Data()

    mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    mutating func append(_ chunk: Data) -> [MicAirSPPFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var frames: [MicAirSPPFrame] = []

        while buffer.count >= 6 {
            guard let syncOffset = findSyncOffset() else {
                if let last = buffer.last, last == 0xFC {
                    buffer = Data([0xFC])
                } else {
                    buffer.removeAll(keepingCapacity: true)
                }
                break
            }
            if syncOffset > 0 {
                buffer.removeSubrange(0..<syncOffset)
            }
            guard buffer.count >= 6 else { break }

            let proto = buffer[2]
            if proto == 0xFD {
                guard buffer.count >= 8 else { break }
                let payloadLen = Int(buffer[6]) | (Int(buffer[7]) << 8)
                if payloadLen > 2048 {
                    buffer.removeFirst(2)
                    continue
                }
                let totalLen = 8 + payloadLen
                guard buffer.count >= totalLen else { break }
                let packet = Data(buffer[0..<totalLen])
                buffer.removeSubrange(0..<totalLen)
                frames.append(MicAirSPPFrame(proto: proto, cmd: packet[3], raw: packet))
            } else if proto == 0xFE {
                let payloadLen = Int(buffer[5])
                let totalLen = 6 + payloadLen
                guard buffer.count >= totalLen else { break }
                let packet = Data(buffer[0..<totalLen])
                buffer.removeSubrange(0..<totalLen)
                frames.append(MicAirSPPFrame(proto: proto, cmd: packet[3], raw: packet))
            } else {
                buffer.removeFirst(2)
            }
        }
        return frames
    }

    private func findSyncOffset() -> Int? {
        let count = buffer.count
        guard count >= 2 else { return nil }
        return buffer.withUnsafeBytes { raw -> Int? in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            for i in 0..<(count - 1) {
                if ptr[i] == 0xFC && ptr[i + 1] == 0xEF {
                    return i
                }
            }
            return nil
        }
    }
}

private final class MicAirLC3Decoder {
    private var decoderMem: UnsafeMutableRawPointer?
    private var decoder: lc3_decoder_t?
    private var pcm32 = [Int32](repeating: 0, count: micAirLC3FrameSamples)
    private var floatScratch = [Float](repeating: 0, count: micAirLC3FrameSamples)

    init() {
        reset()
    }

    deinit {
        if let mem = decoderMem {
            mem.deallocate()
        }
    }

    var isReady: Bool {
        decoder != nil
    }

    func reset() {
        let needed = Int(lc3_decoder_size(micAirLC3DtUs, micAirLC3SampleRateHz))
        guard needed > 0 else { return }
        if decoderMem == nil {
            decoderMem = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: 16)
        }
        guard let mem = decoderMem else { return }
        memset(mem, 0, needed)
        decoder = lc3_setup_decoder(micAirLC3DtUs, micAirLC3SampleRateHz, 0, mem)
    }

    /// Decodes one 10 ms (120 B) LC3 frame (or runs PLC when `framePtr == nil`) and pushes 480 Float32 mono samples into `ring`.
    @discardableResult
    func decode(framePtr: UnsafePointer<UInt8>?, byteCount: Int32, into ring: OpaquePointer) -> Bool {
        guard let dec = decoder else { return false }
        let ret = pcm32.withUnsafeMutableBufferPointer { pcmBuf -> Int32 in
            lc3_decode(dec, framePtr, byteCount, LC3_PCM_FORMAT_S24, pcmBuf.baseAddress, 1)
        }
        guard ret >= 0 else { return false }

        // Insta360 Mic Air packs 16-bit PCM into 24-bit LC3 scale (1/256 = -48.16 dB),
        // so the signed 24-bit integer output from LC3_PCM_FORMAT_S24 already sits in [-32768, 32767].
        let invScale: Float = 1.0 / 32768.0
        for i in 0..<micAirLC3FrameSamples {
            let v = Float(pcm32[i]) * invScale
            floatScratch[i] = min(1.0, max(-1.0, v))
        }
        floatScratch.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            _ = mic_air_ring_write(ring, base, UInt32(micAirLC3FrameSamples))
        }
        return true
    }
}

private struct BlackHoleRenderContext {
    var ring: OpaquePointer
    var scratch: UnsafeMutablePointer<Float>
    var scratchCapacity: Int
    var deviceSampleRate: Double
    var resamplePhase: Double
    var prevSample: Float
    var currSample: Float
    var hasResamplePair: Bool
    var lastOutputSample: Float
    var primed: Bool
}

private let blackHoleOutputIOProc: AudioDeviceIOProc = { _, _, _, _, outOutputData, _, inClientData in
    guard let clientData = inClientData else { return noErr }
    let ctx = clientData.assumingMemoryBound(to: BlackHoleRenderContext.self)
    let buffers = UnsafeMutableAudioBufferListPointer(outOutputData)
    guard !buffers.isEmpty else { return noErr }

    let firstBuf = buffers[0]
    let channelsPerBuffer = Int(max(1, firstBuf.mNumberChannels))
    let totalFloatsInFirst = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
    let frameCount = totalFloatsInFirst / channelsPerBuffer
    guard frameCount > 0 else { return noErr }

    let ring = ctx.pointee.ring
    // Consumer-only trim keeps streaming latency tight (~60 ms target, <= 150 ms ceiling)
    _ = mic_air_ring_trim_to(ring, 7200, 2880)

    let sr = ctx.pointee.deviceSampleRate
    let direct48k = abs(sr - 48_000.0) <= 1.0
    let count = min(frameCount, ctx.pointee.scratchCapacity)
    let scratch = ctx.pointee.scratch

    // Pre-buffer 50 ms (2400 samples) before playback starts to absorb 30 ms BT ACL bursts + jitter cleanly.
    if !ctx.pointee.primed {
        if mic_air_ring_available(ring) < 2400 {
            memset(scratch, 0, count * MemoryLayout<Float>.size)
            for buf in buffers {
                guard let rawPtr = buf.mData else { continue }
                memset(rawPtr, 0, Int(buf.mDataByteSize))
            }
            return noErr
        }
        ctx.pointee.primed = true
    }

    if direct48k {
        let got = Int(mic_air_ring_read(ring, scratch, UInt32(count)))
        if got > 0 {
            ctx.pointee.lastOutputSample = scratch[got - 1]
        }
        if got < count {
            let tail = ctx.pointee.lastOutputSample
            let fadeLen = min(64, count - got)
            for i in 0..<fadeLen {
                let gain = Float(fadeLen - 1 - i) / Float(max(1, fadeLen))
                scratch[got + i] = tail * gain
            }
            if got + fadeLen < count {
                memset(scratch.advanced(by: got + fadeLen), 0, (count - got - fadeLen) * MemoryLayout<Float>.size)
            }
            ctx.pointee.lastOutputSample = 0.0
            if got == 0 {
                ctx.pointee.primed = false
            }
        }
    } else {
        // Fallback linear resampler if another app locked BlackHole 2ch to a non-48 kHz rate (e.g. 44.1 kHz)
        let step = 48_000.0 / max(8_000.0, sr)
        var phase = ctx.pointee.resamplePhase
        var prevS = ctx.pointee.prevSample
        var currS = ctx.pointee.currSample
        var hasPair = ctx.pointee.hasResamplePair
        var oneSample: Float = 0

        if !hasPair {
            if mic_air_ring_read(ring, &oneSample, 1) == 1 {
                prevS = oneSample
                if mic_air_ring_read(ring, &oneSample, 1) == 1 {
                    currS = oneSample
                    hasPair = true
                }
            }
        }

        var produced = 0
        for i in 0..<count {
            if !hasPair {
                break
            }
            while phase >= 1.0 {
                phase -= 1.0
                prevS = currS
                if mic_air_ring_read(ring, &oneSample, 1) == 1 {
                    currS = oneSample
                } else {
                    hasPair = false
                    break
                }
            }
            if !hasPair {
                break
            }
            let frac = Float(phase)
            let s = prevS + (currS - prevS) * frac
            scratch[i] = s
            ctx.pointee.lastOutputSample = s
            phase += step
            produced = i + 1
        }
        ctx.pointee.resamplePhase = phase
        ctx.pointee.prevSample = prevS
        ctx.pointee.currSample = currS
        ctx.pointee.hasResamplePair = hasPair

        if produced < count {
            let tail = ctx.pointee.lastOutputSample
            let fadeLen = min(64, count - produced)
            for i in 0..<fadeLen {
                let gain = Float(fadeLen - 1 - i) / Float(max(1, fadeLen))
                scratch[produced + i] = tail * gain
            }
            if produced + fadeLen < count {
                memset(scratch.advanced(by: produced + fadeLen), 0, (count - produced - fadeLen) * MemoryLayout<Float>.size)
            }
            ctx.pointee.lastOutputSample = 0.0
            if produced == 0 {
                ctx.pointee.primed = false
            }
        }
    }

    // Write mono float buffer into every output buffer/channel (supports both interleaved stereo and non-interleaved)
    for buf in buffers {
        guard let rawPtr = buf.mData else { continue }
        let outFloats = rawPtr.assumingMemoryBound(to: Float.self)
        let chCount = Int(max(1, buf.mNumberChannels))
        let bufFrames = Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * chCount)
        let writeFrames = min(bufFrames, count)
        if chCount == 1 {
            memcpy(outFloats, scratch, writeFrames * MemoryLayout<Float>.size)
            if writeFrames < bufFrames {
                memset(outFloats.advanced(by: writeFrames), 0, (bufFrames - writeFrames) * MemoryLayout<Float>.size)
            }
        } else {
            for f in 0..<writeFrames {
                let s = scratch[f]
                let base = f * chCount
                for c in 0..<chCount {
                    outFloats[base + c] = s
                }
            }
            if writeFrames < bufFrames {
                memset(outFloats.advanced(by: writeFrames * chCount), 0, (bufFrames - writeFrames) * chCount * MemoryLayout<Float>.size)
            }
        }
    }

    return noErr
}

private final class BlackHoleAudioOutput {
    private let ring: OpaquePointer
    private var contextPtr: UnsafeMutablePointer<BlackHoleRenderContext>?
    private var scratchPtr: UnsafeMutablePointer<Float>?
    private var ioProcID: AudioDeviceIOProcID?
    private(set) var deviceID: AudioDeviceID?
    private(set) var deviceName: String?
    private(set) var actualSampleRate: Double = 48_000.0
    private(set) var isRunning: Bool = false

    init() {
        guard let r = mic_air_ring_create() else {
            fatalError("Failed to allocate MicAirAudioRing")
        }
        self.ring = r
    }

    deinit {
        stop()
        mic_air_ring_destroy(ring)
    }

    var ringHandle: OpaquePointer { ring }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        guard let devID = findBlackHole2chAudioDevice() else {
            log("BT AUDIO WARN: BlackHole 2ch not found (side button still works; install blackhole-2ch for BT audio)")
            return false
        }

        let name = audioDeviceName(devID)
        var sr = nominalSampleRate(of: devID)
        if abs(sr - 48_000.0) > 1.0 {
            if setNominalSampleRate(of: devID, rate: 48_000.0) {
                sr = nominalSampleRate(of: devID)
            }
        }
        if sr <= 0 { sr = 48_000.0 }

        mic_air_ring_reset(ring)

        let cap = 4096
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        scratch.initialize(repeating: 0, count: cap)
        let ctx = UnsafeMutablePointer<BlackHoleRenderContext>.allocate(capacity: 1)
        ctx.initialize(to: BlackHoleRenderContext(
            ring: ring,
            scratch: scratch,
            scratchCapacity: cap,
            deviceSampleRate: sr,
            resamplePhase: 0.0,
            prevSample: 0.0,
            currSample: 0.0,
            hasResamplePair: false,
            lastOutputSample: 0.0,
            primed: false
        ))

        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcID(devID, blackHoleOutputIOProc, ctx, &procID)
        guard createStatus == noErr, let validProcID = procID else {
            ctx.deinitialize(count: 1)
            ctx.deallocate()
            scratch.deinitialize(count: cap)
            scratch.deallocate()
            log("BT AUDIO ERROR: AudioDeviceCreateIOProcID failed for \(name) (status=\(createStatus))")
            return false
        }

        let startStatus = AudioDeviceStart(devID, validProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(devID, validProcID)
            ctx.deinitialize(count: 1)
            ctx.deallocate()
            scratch.deinitialize(count: cap)
            scratch.deallocate()
            log("BT AUDIO ERROR: AudioDeviceStart failed for \(name) (status=\(startStatus))")
            return false
        }

        self.deviceID = devID
        self.deviceName = name
        self.actualSampleRate = sr
        self.ioProcID = validProcID
        self.contextPtr = ctx
        self.scratchPtr = scratch
        self.isRunning = true
        log("BT AUDIO: Streaming 48 kHz LC3 -> \(name) (deviceRate=\(Int(sr)) Hz)")
        return true
    }

    func stop() {
        guard isRunning, let devID = deviceID, let procID = ioProcID else { return }
        _ = AudioDeviceStop(devID, procID)
        _ = AudioDeviceDestroyIOProcID(devID, procID)
        if let ctx = contextPtr {
            ctx.deinitialize(count: 1)
            ctx.deallocate()
            contextPtr = nil
        }
        if let scratch = scratchPtr {
            scratch.deinitialize(count: 4096)
            scratch.deallocate()
            scratchPtr = nil
        }
        self.ioProcID = nil
        self.deviceID = nil
        self.deviceName = nil
        self.isRunning = false
        mic_air_ring_reset(ring)
        log("BT AUDIO: Stopped BlackHole 2ch output bridge")
    }

    private func nominalSampleRate(of deviceID: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr else {
            return 0
        }
        return rate
    }

    private func setNominalSampleRate(of deviceID: AudioDeviceID, rate: Double) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var target: Float64 = rate
        let size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &target) == noErr
    }
}

private final class BluetoothMicAirManager: NSObject, IOBluetoothRFCOMMChannelDelegate {
    private let audioQueue = DispatchQueue(label: "com.kral.mic-air-hotkey.bt-audio", qos: .userInteractive)
    private let audioOutput = BlackHoleAudioOutput()
    private let lc3Decoder = MicAirLC3Decoder()
    private var sppParser = MicAirSPPParser()

    private var activeDevice: IOBluetoothDevice?
    private var channel: IOBluetoothRFCOMMChannel?
    private var connectNotification: IOBluetoothUserNotification?
    private var reconnectWorkItem: DispatchWorkItem?
    private var watchdogTimer: DispatchSourceTimer?
    private var pendingRetryWorkItem: DispatchWorkItem?
    private var connectTimeoutWorkItem: DispatchWorkItem?
    private var handshakeWorkItems: [DispatchWorkItem] = []

    private var usbRXPresent: Bool = false
    private var userManuallyDisconnected: Bool = false
    private var isSuspendedForSleepOrShutdown: Bool = false
    private var isOpeningBaseband: Bool = false
    private var isOpeningRFCOMM: Bool = false
    private var isAwaitingFirstFrame: Bool = false
    private var hasReceivedValidFrame: Bool = false
    private var audioQueuePromotedGeneration: UInt64 = 0
    private var rfcommAttempt: Int = 0
    private var connectionGeneration: UInt64 = 0
    private var consecutiveEmptyTimeouts: Int = 0
    private var repliedCameraType: Bool = false
    private var sentSppWakeup: Bool = false
    private var lastRxTime: Date = .distantPast
    private var lastAudioSeq: UInt16?
    private var suppressReconnectLogUntil: Date = .distantPast

    private(set) var isConnected: Bool = false
    private(set) var pairedDeviceName: String?
    private(set) var batteryPercent: Int?
    private(set) var isDenoiseEnabled: Bool?
    private(set) var isLedEnabled: Bool?
    private(set) var firmwareVersion: String?
    private(set) var rxAudioPackets: UInt64 = 0
    private(set) var crcErrors: UInt64 = 0
    private(set) var plcFrames: UInt64 = 0
    private(set) var btButtonCount: UInt64 = 0

    var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: btDirectEnabledDefaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: btDirectEnabledDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: btDirectEnabledDefaultsKey)
            log("BT: Bluetooth Direct mode \(newValue ? "enabled" : "disabled")")
            if newValue {
                userManuallyDisconnected = false
                consecutiveEmptyTimeouts = 0
                registerConnectNotification()
                scheduleNextReconnect(after: 6)
                if !usbRXPresent {
                    attemptConnect(userInitiated: true)
                }
            } else {
                unregisterConnectNotification()
                cancelReconnectTimer()
                disconnect(reason: "disabled by user", manual: false)
            }
            controller.onStateChanged?()
        }
    }

    var isConnecting: Bool {
        isOpeningBaseband || isOpeningRFCOMM || isAwaitingFirstFrame
    }

    var connectedDisplayName: String {
        let base = pairedDeviceName ?? "Insta360 Mic Air"
        if let bat = batteryPercent {
            return "\(base)（蓝牙直连 · \(bat)%）"
        }
        return "\(base)（蓝牙直连）"
    }

    var stateDescription: String {
        if usbRXPresent { return "yielded-to-usb-rx" }
        if !isEnabled { return "disabled" }
        if isConnected { return "connected" }
        if isConnecting { return "connecting" }
        if findPairedMicAirDevice() == nil { return "not-paired" }
        return userManuallyDisconnected ? "disconnected-manual" : "scanning"
    }

    var audioBridgeSummary: String {
        if audioOutput.isRunning, let name = audioOutput.deviceName {
            return "\(name) (\(Int(audioOutput.actualSampleRate))Hz, pkts=\(rxAudioPackets), crcErr=\(crcErrors), plc=\(plcFrames))"
        }
        if findBlackHole2chAudioDevice() != nil {
            return "BlackHole 2ch (standby)"
        }
        return "BlackHole 2ch missing"
    }

    var diagnosticBrief: String {
        var parts: [String] = []
        if let fw = firmwareVersion { parts.append("FW \(fw)") }
        if let bat = batteryPercent { parts.append("bat=\(bat)%") }
        if let dn = isDenoiseEnabled { parts.append("denoise=\(dn ? "on" : "off")") }
        parts.append("audio=\(audioOutput.isRunning ? "BlackHole" : "off")")
        return parts.joined(separator: ", ")
    }

    var hasPairedMicAir: Bool {
        findPairedMicAirDevice() != nil
    }

    var isBlackHoleAvailable: Bool {
        findBlackHole2chAudioDevice() != nil
    }

    var isAudioBridgeRunning: Bool {
        audioOutput.isRunning
    }

    func start() {
        isSuspendedForSleepOrShutdown = false
        usbRXPresent = controller.isUSBDeviceConnected
        if let dev = findPairedMicAirDevice() {
            pairedDeviceName = dev.name ?? "Insta360 Mic Air"
        }
        registerConnectNotification()
        scheduleNextReconnect(after: 6)
        if isEnabled && !usbRXPresent {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
                self?.attemptConnect(userInitiated: false)
            }
        }
    }

    func stopForShutdownOrSleep(reason: String) {
        isSuspendedForSleepOrShutdown = true
        unregisterConnectNotification()
        cancelReconnectTimer()
        disconnect(reason: reason, manual: false)
    }

    func resumeAfterWake() {
        isSuspendedForSleepOrShutdown = false
        consecutiveEmptyTimeouts = 0
        registerConnectNotification()
        scheduleNextReconnect(after: 4)
        guard isEnabled && !usbRXPresent && !userManuallyDisconnected else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(800)) { [weak self] in
            self?.attemptConnect(userInitiated: false)
        }
    }

    func handleUSBDevicePresenceChanged(connected: Bool) {
        let changed = usbRXPresent != connected
        usbRXPresent = connected
        if connected {
            cancelReconnectTimer()
            if isConnected || isConnecting {
                log("BT: USB RX connected -> yielding Bluetooth Direct link")
                disconnect(reason: "USB RX connected", manual: false)
            }
        } else if changed && isEnabled && !userManuallyDisconnected {
            log("BT: USB RX disconnected -> resuming Bluetooth Direct auto-connect")
            consecutiveEmptyTimeouts = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600)) { [weak self] in
                self?.attemptConnect(userInitiated: false)
            }
        }
    }

    func handleCoreAudioRestart() {
        guard isConnected else { return }
        log("BT AUDIO: Restarting BlackHole 2ch bridge after coreaudiod restart")
        audioOutput.stop()
        if audioOutput.start() {
            micMonitor.setBluetoothAudioBridgeDevice(audioOutput.deviceID)
        } else {
            micMonitor.setBluetoothAudioBridgeDevice(nil)
        }
        controller.onStateChanged?()
    }

    func connectManually() {
        userManuallyDisconnected = false
        consecutiveEmptyTimeouts = 0
        guard isEnabled else {
            isEnabled = true
            return
        }
        guard !usbRXPresent else {
            log("BT: Cannot connect Bluetooth Direct while USB RX is plugged in")
            return
        }
        cancelReconnectTimer()
        attemptConnect(userInitiated: true)
    }

    func disconnectManually() {
        disconnect(reason: "manual disconnect", manual: true)
    }

    func setDenoise(_ enabled: Bool) {
        guard isConnected else { return }
        let val: UInt8 = enabled ? 1 : 0
        // Verified from X5 RTOS 0x36f820 (SetTRCDenoise) -> instaAIP:0x30b60 -> 0x13284(0x82, &val, 4)
        let pkt = makeMicAirHostPacket(cmd: 0xF3, payload: [0x82, 0x04, val, 0x00, 0x00, 0x00])
        sendHostPacket(label: "SetDenoise(\(val))", bytes: pkt)
        isDenoiseEnabled = enabled
        controller.onStateChanged?()
    }

    func setIndicatorLed(_ enabled: Bool) {
        guard isConnected else { return }
        let val: UInt8 = enabled ? 1 : 0
        // Verified from X5 RTOS 0x36f8c0 (SetTRCIndicateLight) -> instaAIP:0x30b28 -> 0x13284(0x8b, &val, 4)
        let pkt = makeMicAirHostPacket(cmd: 0xF3, payload: [0x8B, 0x04, val, 0x00, 0x00, 0x00])
        sendHostPacket(label: "SetIndicatorLed(\(val))", bytes: pkt)
        isLedEnabled = enabled
        controller.onStateChanged?()
    }

    private func registerConnectNotification() {
        guard connectNotification == nil else { return }
        connectNotification = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(handleAnyDeviceConnected(_:device:)))
    }

    private func unregisterConnectNotification() {
        connectNotification?.unregister()
        connectNotification = nil
    }

    @objc private func handleAnyDeviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let name = (device.name ?? "").lowercased()
        guard name.contains("insta360 mic air") || name.contains("mic air") else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isEnabled, !self.usbRXPresent,
                  !self.userManuallyDisconnected, !self.isSuspendedForSleepOrShutdown else { return }
            guard !self.isConnected, !self.isConnecting else { return }
            log("BT: System connect notification for \(device.name ?? "Insta360 Mic Air") -> opening RFCOMM immediately")
            self.consecutiveEmptyTimeouts = 0
            self.cancelReconnectTimer()
            self.activeDevice = device
            self.pairedDeviceName = device.name ?? "Insta360 Mic Air"
            self.rfcommAttempt = 0
            self.connectionGeneration &+= 1
            let gen = self.connectionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
                guard let self = self, self.connectionGeneration == gen,
                      self.isEnabled, !self.usbRXPresent, !self.userManuallyDisconnected,
                      !self.isConnected, !self.isConnecting else { return }
                self.openRFCOMM(on: device, generation: gen)
            }
        }
    }

    private func cancelReconnectTimer() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
    }

    private func currentReconnectDelaySec() -> Double {
        switch consecutiveEmptyTimeouts {
        case 0: return 4.0
        case 1: return 6.0
        case 2: return 10.0
        case 3: return 15.0
        default: return 20.0
        }
    }

    private func scheduleNextReconnect(after delaySec: Double? = nil) {
        cancelReconnectTimer()
        guard isEnabled, !usbRXPresent, !userManuallyDisconnected, !isSuspendedForSleepOrShutdown else { return }
        let wait = delaySec ?? currentReconnectDelaySec()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.reconnectWorkItem = nil
            guard self.isEnabled, !self.usbRXPresent, !self.userManuallyDisconnected,
                  !self.isConnected, !self.isConnecting else { return }
            self.attemptConnect(userInitiated: false)
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    private func findPairedMicAirDevice() -> IOBluetoothDevice? {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return nil
        }
        return paired.first { dev in
            let name = (dev.name ?? "").lowercased()
            return name.contains("insta360 mic air") || name.contains("mic air")
        }
    }

    private func attemptConnect(userInitiated: Bool) {
        guard isEnabled, !usbRXPresent, !isConnected, !isConnecting else { return }
        cancelReconnectTimer()
        guard let dev = findPairedMicAirDevice() else {
            if userInitiated {
                log("BT: No paired Insta360 Mic Air found in macOS Bluetooth settings")
            }
            pairedDeviceName = nil
            scheduleNextReconnect(after: 8)
            return
        }

        activeDevice = dev
        pairedDeviceName = dev.name ?? "Insta360 Mic Air"
        rfcommAttempt = 0
        pendingRetryWorkItem?.cancel()
        pendingRetryWorkItem = nil
        connectionGeneration &+= 1
        let gen = connectionGeneration

        if dev.isConnected() {
            if userInitiated || Date() >= suppressReconnectLogUntil {
                log("BT: Paired \(pairedDeviceName ?? "Mic Air") baseband already connected -> opening RFCOMM Ch \(micAirRFCOMMChannelID)")
                suppressReconnectLogUntil = Date().addingTimeInterval(30)
            }
            openRFCOMM(on: dev, generation: gen)
            return
        }

        isOpeningBaseband = true
        controller.onStateChanged?()
        if userInitiated || Date() >= suppressReconnectLogUntil {
            log("BT: Connecting baseband to \(pairedDeviceName ?? "Mic Air") (\(dev.addressString ?? "?"))...")
            suppressReconnectLogUntil = Date().addingTimeInterval(30)
        }
        scheduleConnectTimeout(stage: "baseband", generation: gen, timeoutSec: 6.5)
        let ret = dev.openConnection(self, withPageTimeout: 5000, authenticationRequired: false)
        if ret != kIOReturnSuccess {
            cancelConnectTimeout()
            isOpeningBaseband = false
            controller.onStateChanged?()
            if userInitiated {
                log("BT: openConnection start failed (0x\(String(UInt32(bitPattern: ret), radix: 16)))")
            }
            scheduleNextReconnect()
        }
    }

    private func scheduleConnectTimeout(stage: String, generation: UInt64, timeoutSec: Double = 6.5) {
        connectTimeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.connectionGeneration == generation else { return }
            self.connectTimeoutWorkItem = nil
            guard !self.isConnected, self.isOpeningBaseband || self.isOpeningRFCOMM || self.isAwaitingFirstFrame else { return }
            if Date() >= self.suppressReconnectLogUntil {
                log("BT: \(stage) connect attempt timed out -> resetting connecting state")
                self.suppressReconnectLogUntil = Date().addingTimeInterval(30)
            }
            self.connectionGeneration &+= 1
            self.isOpeningBaseband = false
            self.isOpeningRFCOMM = false
            self.isAwaitingFirstFrame = false
            self.cancelHandshakeWorkItems()
            if let ch = self.channel {
                ch.setDelegate(nil)
                if ch.isOpen() {
                    _ = ch.close()
                }
                self.channel = nil
            }
            controller.onStateChanged?()
            self.scheduleNextReconnect()
        }
        connectTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: item)
    }

    private func cancelConnectTimeout() {
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
    }

    @objc(connectionComplete:status:)
    func connectionComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        let gen = connectionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.connectionGeneration == gen else { return }
            self.cancelConnectTimeout()
            self.isOpeningBaseband = false
            guard self.isEnabled, !self.usbRXPresent, !self.userManuallyDisconnected else {
                controller.onStateChanged?()
                return
            }
            guard status == kIOReturnSuccess, let dev = device else {
                controller.onStateChanged?()
                self.scheduleNextReconnect()
                return
            }
            log("BT: Baseband connected to \(dev.name ?? "Mic Air") -> opening RFCOMM Ch \(micAirRFCOMMChannelID)")
            self.openRFCOMM(on: dev, generation: gen)
        }
    }

    private func openRFCOMM(on device: IOBluetoothDevice, generation: UInt64) {
        guard connectionGeneration == generation, isEnabled, !usbRXPresent, !userManuallyDisconnected else { return }
        rfcommAttempt += 1
        isOpeningRFCOMM = true
        controller.onStateChanged?()
        scheduleConnectTimeout(stage: "rfcomm", generation: generation, timeoutSec: 6.5)

        var ch: IOBluetoothRFCOMMChannel?
        let ret = device.openRFCOMMChannelAsync(&ch, withChannelID: micAirRFCOMMChannelID, delegate: self)
        if ret != kIOReturnSuccess {
            cancelConnectTimeout()
            isOpeningRFCOMM = false
            if rfcommAttempt < 2 {
                scheduleRFCOMMRetry(on: device, status: ret, generation: generation)
            } else {
                log("BT: openRFCOMMChannelAsync failed (0x\(String(UInt32(bitPattern: ret), radix: 16)))")
                controller.onStateChanged?()
                scheduleNextReconnect()
            }
            return
        }
        self.channel = ch
    }

    private func scheduleRFCOMMRetry(on device: IOBluetoothDevice, status: IOReturn, generation: UInt64) {
        pendingRetryWorkItem?.cancel()
        log("BT: RFCOMM Ch \(micAirRFCOMMChannelID) attempt \(rfcommAttempt) failed (0x\(String(UInt32(bitPattern: status), radix: 16))), retrying in 0.6s")
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.connectionGeneration == generation,
                  self.isEnabled, !self.usbRXPresent, !self.userManuallyDisconnected, !self.isConnected else { return }
            self.openRFCOMM(on: device, generation: generation)
        }
        pendingRetryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600), execute: item)
    }

    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        let gen = connectionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.connectionGeneration == gen else {
                rfcommChannel?.setDelegate(nil)
                if rfcommChannel?.isOpen() == true { _ = rfcommChannel?.close() }
                return
            }
            self.cancelConnectTimeout()
            self.isOpeningRFCOMM = false
            guard error == kIOReturnSuccess, let ch = rfcommChannel, ch.isOpen() else {
                self.channel = nil
                if self.rfcommAttempt < 2, let dev = self.activeDevice, self.isEnabled, !self.usbRXPresent, !self.userManuallyDisconnected {
                    self.scheduleRFCOMMRetry(on: dev, status: error, generation: gen)
                } else {
                    log("BT: RFCOMM Ch \(micAirRFCOMMChannelID) open failed (0x\(String(UInt32(bitPattern: error), radix: 16)))")
                    controller.onStateChanged?()
                    self.scheduleNextReconnect()
                }
                return
            }

            self.channel = ch
            self.isAwaitingFirstFrame = true
            self.hasReceivedValidFrame = false
            self.repliedCameraType = false
            self.sentSppWakeup = false
            self.lastRxTime = Date()
            self.rxAudioPackets = 0
            self.crcErrors = 0
            self.plcFrames = 0
            self.audioQueue.sync {
                self.sppParser.reset()
                self.lc3Decoder.reset()
                self.lastAudioSeq = nil
                self.audioQueuePromotedGeneration = 0
            }

            // Do not switch system default input or announce connected until the first valid frame arrives.
            self.startWatchdog(generation: gen)
            self.scheduleHandshakeSequence(generation: gen)
            controller.onStateChanged?()
        }
    }

    private func promoteLinkToConnected(generation: UInt64) {
        guard connectionGeneration == generation, isAwaitingFirstFrame, !isConnected else { return }
        guard let ch = channel, ch.isOpen() else { return }
        isAwaitingFirstFrame = false
        hasReceivedValidFrame = true
        isConnected = true
        consecutiveEmptyTimeouts = 0
        suppressReconnectLogUntil = .distantPast

        let bridgeStarted = audioOutput.start()
        micMonitor.setBluetoothAudioBridgeDevice(bridgeStarted ? audioOutput.deviceID : nil)
        controller.isBluetoothConnected = true
        log("BT CONNECTED: \(pairedDeviceName ?? "Insta360 Mic Air") (RFCOMM Ch \(micAirRFCOMMChannelID), bridge=\(bridgeStarted ? (audioOutput.deviceName ?? "BlackHole 2ch") : "none"))")
        controller.onStateChanged?()
    }

    private func scheduleHandshakeSequence(generation: UInt64) {
        cancelHandshakeWorkItems()

        // Step 1 (+80ms): GetAudioFeature -> wakes Mic Air to report SN/FW/battery/denoise/LED & ask 0x57
        let step1 = DispatchWorkItem { [weak self] in
            guard let self = self, self.connectionGeneration == generation, (self.isConnected || self.isAwaitingFirstFrame) else { return }
            let pkt = makeMicAirHostPacket(cmd: 0xF3, payload: [0x02, 0x00])
            self.sendHostPacket(label: "GetAudioFeature(0xf3 02 00)", bytes: pkt)
        }
        // Step 2 (+750ms fallback): SppWakeup if 0x57 reply path didn't already send it
        let step2 = DispatchWorkItem { [weak self] in
            guard let self = self, self.connectionGeneration == generation, (self.isConnected || self.isAwaitingFirstFrame), !self.sentSppWakeup else { return }
            self.sendSppWakeup()
        }
        // Step 3 (+1200ms fallback): NotifyCameraType if Mic Air didn't explicitly query 0x57 first
        let step3 = DispatchWorkItem { [weak self] in
            guard let self = self, self.connectionGeneration == generation, (self.isConnected || self.isAwaitingFirstFrame), !self.repliedCameraType else { return }
            self.sendCameraTypeReply(generation: generation)
        }
        handshakeWorkItems = [step1, step2, step3]
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: step1)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(750), execute: step2)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1200), execute: step3)
    }

    private func cancelHandshakeWorkItems() {
        handshakeWorkItems.forEach { $0.cancel() }
        handshakeWorkItems.removeAll()
    }

    private func sendSppWakeup() {
        guard !sentSppWakeup else { return }
        sentSppWakeup = true
        let pkt = makeMicAirHostPacket(cmd: 0x07, payload: Array(micAirHostSNSuffix.utf8))
        sendHostPacket(label: "SppWakeup(0x07)", bytes: pkt)
    }

    private func sendCameraTypeReply(generation: UInt64) {
        guard connectionGeneration == generation else { return }
        repliedCameraType = true
        let pkt = makeMicAirHostPacket(cmd: 0x57, payload: Array(micAirHostCameraID.utf8))
        sendHostPacket(label: "NotifyCameraType(0x57)", bytes: pkt)
        if !sentSppWakeup {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                guard let self = self, self.connectionGeneration == generation, (self.isConnected || self.isAwaitingFirstFrame), !self.sentSppWakeup else { return }
                self.sendSppWakeup()
            }
        }
    }

    private func sendHostPacket(label: String, bytes: [UInt8]) {
        guard let ch = channel, ch.isOpen() else { return }
        var mutable = bytes
        let r = ch.writeAsync(&mutable, length: UInt16(mutable.count), refcon: nil)
        if r != kIOReturnSuccess {
            log("BT TX ERROR [\(label)]: 0x\(String(UInt32(bitPattern: r), radix: 16))")
        } else {
            log("BT TX [\(label)] (\(bytes.count)B)")
        }
    }

    private func startWatchdog(generation: UInt64) {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.connectionGeneration == generation else { return }
            guard self.isConnected || self.isAwaitingFirstFrame else { return }
            let silentSec = Date().timeIntervalSince(self.lastRxTime)
            let threshold: Double = self.isAwaitingFirstFrame ? 4.5 : 5.0
            if silentSec > threshold {
                let wasAwaiting = self.isAwaitingFirstFrame
                var resetBaseband = false
                if wasAwaiting && !self.hasReceivedValidFrame {
                    self.consecutiveEmptyTimeouts += 1
                    resetBaseband = self.consecutiveEmptyTimeouts >= 2
                    log("BT WATCHDOG: No valid frame for \(String(format: "%.1f", silentSec))s (emptyCount=\(self.consecutiveEmptyTimeouts)\(resetBaseband ? ", resetting baseband" : ""))")
                } else {
                    log("BT WATCHDOG: No data for \(String(format: "%.1f", silentSec))s -> closing stale link")
                }
                self.disconnect(reason: "rx watchdog timeout", manual: false, closeBaseband: resetBaseband)
            }
        }
        watchdogTimer = timer
        timer.resume()
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataLength > 0, channel === rfcommChannel else { return }
        let gen = connectionGeneration
        let chunk = Data(bytes: dataPointer, count: dataLength)
        lastRxTime = Date()
        audioQueue.async { [weak self] in
            self?.processIncomingChunk(chunk, generation: gen)
        }
    }

    private func processIncomingChunk(_ chunk: Data, generation: UInt64) {
        let frames = sppParser.append(chunk)
        for frame in frames {
            guard frame.proto == 0xFD else { continue }
            switch frame.cmd {
            case 0xF1, 0x86, 0xCE, 0x84, 0x57, 0xF3:
                if audioQueuePromotedGeneration != generation {
                    audioQueuePromotedGeneration = generation
                    DispatchQueue.main.async { [weak self] in
                        self?.promoteLinkToConnected(generation: generation)
                    }
                }
            default:
                break
            }
            switch frame.cmd {
            case 0xF1:
                handleAudioPacket(frame.raw)
            case 0x86:
                handleButtonPacket(frame.raw)
            case 0xCE:
                handleBatteryPacket(frame.raw)
            case 0x84:
                handleDeviceInfoPacket(frame.raw)
            case 0x57:
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.connectionGeneration == generation, (self.isConnected || self.isAwaitingFirstFrame) else { return }
                    self.sendCameraTypeReply(generation: generation)
                }
            case 0xF3:
                handleFeaturePacket(frame.raw)
            default:
                break
            }
        }
    }

    private func handleAudioPacket(_ pkt: Data) {
        guard pkt.count == micAirAudioPacketSize else { return }
        let expectedCRC = UInt16(pkt[10]) | (UInt16(pkt[11]) << 8)
        let computedCRC = crc16X25(pkt.subdata(in: 16..<micAirAudioPacketSize))
        guard computedCRC == expectedCRC else {
            crcErrors += 1
            return
        }

        let seq = UInt16(pkt[8]) | (UInt16(pkt[9]) << 8)
        let ring = audioOutput.ringHandle
        if let prev = lastAudioSeq {
            let gap = Int(seq &- prev) &- 1
            if gap > 0 && gap <= 3 {
                for _ in 0..<(gap * 3) {
                    _ = lc3Decoder.decode(framePtr: nil, byteCount: 0, into: ring)
                    plcFrames += 1
                }
            }
        }
        lastAudioSeq = seq
        rxAudioPackets += 1

        pkt.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for sub in 0..<3 {
                let frameOffset = 16 + sub * 128 + 8
                if !lc3Decoder.decode(framePtr: base.advanced(by: frameOffset), byteCount: Int32(micAirLC3FrameBytes), into: ring) {
                    _ = lc3Decoder.decode(framePtr: nil, byteCount: 0, into: ring)
                    plcFrames += 1
                }
            }
        }
    }

    private func handleButtonPacket(_ pkt: Data) {
        guard pkt.count >= 11 else { return }
        let buttonID = pkt[9]
        let state = pkt[10]
        let eventTimeMs = monotonicTimeMs()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.btButtonCount += 1
            log("BT EVENT: Side button packet (cmd=0x86, b8=0x\(String(format: "%02x", pkt[8])), id=\(buttonID), state=\(state))")
            guard buttonID == 0 && state == 0 else { return }
            guard !controller.isPaused else {
                log("BT EVENT: Side button ignored while paused")
                return
            }
            controller.handleVoicePress(from: .mic, eventTimeMs: eventTimeMs)
        }
    }

    private func handleBatteryPacket(_ pkt: Data) {
        guard pkt.count >= 11 else { return }
        let bat = Int(pkt[10])
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.batteryPercent != bat {
                self.batteryPercent = bat
                log("BT STATUS: Battery = \(bat)%")
                controller.onStateChanged?()
            }
        }
    }

    private func handleDeviceInfoPacket(_ pkt: Data) {
        guard pkt.count > 8 else { return }
        let payload = pkt.subdata(in: 8..<pkt.count).prefix(while: { $0 != 0 })
        guard let info = String(data: payload, encoding: .utf8), !info.isEmpty else { return }
        var parsedFW: String?
        if let fwRange = info.range(of: "_FW_") {
            let afterFW = info[fwRange.upperBound...]
            if let hwRange = afterFW.range(of: "_HW_") {
                parsedFW = String(afterFW[..<hwRange.lowerBound])
            } else {
                parsedFW = String(afterFW)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.firmwareVersion != (parsedFW ?? info) {
                self.firmwareVersion = parsedFW ?? info
                log("BT STATUS: Device info = \(info)")
                controller.onStateChanged?()
            }
        }
    }

    private func handleFeaturePacket(_ pkt: Data) {
        guard pkt.count >= 9 else { return }
        let subcmd = pkt[8]
        if subcmd == 0x05 && pkt.count >= 11 {
            let denoiseOn = pkt[10] != 0
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.isDenoiseEnabled != denoiseOn {
                    self.isDenoiseEnabled = denoiseOn
                    log("BT STATUS: Denoise = \(denoiseOn ? "ON (green LED)" : "OFF (blue LED)")")
                    controller.onStateChanged?()
                }
            }
        } else if subcmd == 0x10 && pkt.count >= 11 {
            let ledOn = pkt[10] != 0
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.isLedEnabled != ledOn {
                    self.isLedEnabled = ledOn
                    log("BT STATUS: Indicator LED = \(ledOn ? "ON" : "OFF")")
                    controller.onStateChanged?()
                }
            }
        }
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard self.channel == nil || self.channel === rfcommChannel else { return }
            self.handleDisconnected(reason: "RFCOMM closed by peer")
        }
    }

    private func disconnect(reason: String, manual: Bool, closeBaseband: Bool = false) {
        if manual {
            userManuallyDisconnected = true
            consecutiveEmptyTimeouts = 0
            cancelReconnectTimer()
        }
        connectionGeneration &+= 1
        pendingRetryWorkItem?.cancel()
        pendingRetryWorkItem = nil
        cancelConnectTimeout()
        cancelHandshakeWorkItems()
        watchdogTimer?.cancel()
        watchdogTimer = nil
        isOpeningBaseband = false
        isOpeningRFCOMM = false
        isAwaitingFirstFrame = false

        if let ch = channel {
            ch.setDelegate(nil)
            if ch.isOpen() {
                _ = ch.close()
            }
            channel = nil
        }
        if closeBaseband, let dev = activeDevice, dev.isConnected() {
            let ret = dev.closeConnection()
            log("BT: Closed baseband connection for reset (ret=0x\(String(UInt32(bitPattern: ret), radix: 16)))")
        }
        handleDisconnected(reason: reason)
    }

    private func handleDisconnected(reason: String) {
        let wasConnected = isConnected
        connectionGeneration &+= 1
        cancelConnectTimeout()
        cancelHandshakeWorkItems()
        watchdogTimer?.cancel()
        watchdogTimer = nil
        isOpeningBaseband = false
        isOpeningRFCOMM = false
        isAwaitingFirstFrame = false
        hasReceivedValidFrame = false
        channel = nil
        isConnected = false
        batteryPercent = nil
        isDenoiseEnabled = nil
        isLedEnabled = nil
        repliedCameraType = false
        sentSppWakeup = false

        audioQueue.sync {
            self.sppParser.reset()
            self.lastAudioSeq = nil
            self.audioQueuePromotedGeneration = 0
        }
        audioOutput.stop()
        micMonitor.setBluetoothAudioBridgeDevice(nil)
        controller.isBluetoothConnected = false

        if wasConnected {
            log("BT DISCONNECTED: \(pairedDeviceName ?? "Insta360 Mic Air") (\(reason), audioPkts=\(rxAudioPackets), crcErr=\(crcErrors), plc=\(plcFrames))")
            if !controller.isUSBDeviceConnected, controller.isDictating || controller.hasPendingAutoSend {
                controller.resetDictationState(reason: "bluetooth device disconnected")
            }
        }
        if !userManuallyDisconnected && isEnabled && !usbRXPresent {
            scheduleNextReconnect()
        }
        controller.onStateChanged?()
    }
}

private let btManager = BluetoothMicAirManager()

private final class ShortcutRecorderPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var candidateModifierKeyCode: CGKeyCode?
    private var shortcutLabel: NSTextField?
    private var statusLabel: NSTextField?
    private var onCommit: ((CustomShortcut) -> Void)?
    private var onClose: (() -> Void)?

    func show(
        current: CustomShortcut,
        onCommit: @escaping (CustomShortcut) -> Void,
        onClose: @escaping () -> Void
    ) {
        dismiss()
        self.onCommit = onCommit
        self.onClose = onClose

        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 196),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        window.title = "设置自定义语音快捷键"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self

        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = content

        let guide = NSTextField(wrappingLabelWithString: "请直接按下要绑定的快捷键组合（例如 Codex / ChatGPT 全局听写 ⌃⌥D），或单击某个修饰键（如 右 ⌥ / Fn）。按 Esc 取消。")
        guide.frame = NSRect(x: 20, y: 126, width: 340, height: 50)
        guide.font = NSFont.systemFont(ofSize: 12.5)
        guide.textColor = .secondaryLabelColor
        content.addSubview(guide)

        let badge = NSTextField(labelWithString: "当前：\(current.displayString)（等待按键…）")
        badge.frame = NSRect(x: 20, y: 86, width: 340, height: 28)
        badge.alignment = .center
        badge.font = NSFont.monospacedSystemFont(ofSize: 16, weight: .semibold)
        badge.isBezeled = true
        badge.bezelStyle = .roundedBezel
        badge.drawsBackground = true
        badge.backgroundColor = .textBackgroundColor
        badge.isEditable = false
        badge.isSelectable = false
        content.addSubview(badge)
        self.shortcutLabel = badge

        let feedback = NSTextField(labelWithString: "")
        feedback.frame = NSRect(x: 20, y: 58, width: 340, height: 20)
        feedback.alignment = .center
        feedback.font = NSFont.systemFont(ofSize: 11.5)
        feedback.textColor = .systemOrange
        content.addSubview(feedback)
        self.statusLabel = feedback

        let codexButton = NSButton(title: "设为 Codex 默认 (⌃⌥D)", target: self, action: #selector(useCodexPreset))
        codexButton.bezelStyle = .rounded
        codexButton.frame = NSRect(x: 20, y: 16, width: 178, height: 28)
        content.addSubview(codexButton)

        let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancelTapped))
        cancelButton.bezelStyle = .rounded
        cancelButton.frame = NSRect(x: 280, y: 16, width: 80, height: 28)
        content.addSubview(cancelButton)

        self.panel = window
        controller.isRecordingShortcut = true
        installMonitor()

        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func installMonitor() {
        removeMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self = self, let panel = self.panel, panel.isKeyWindow else { return event }
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
            let cleanMods = flags.intersection(CustomShortcut.allowedModifierMask)

            if event.type == .keyDown {
                self.candidateModifierKeyCode = nil
                guard !event.isARepeat else { return nil }
                if event.keyCode == 53 && cleanMods.isEmpty {
                    self.dismiss()
                    return nil
                }
                let candidate = CustomShortcut(keyCode: event.keyCode, modifiers: cleanMods)
                guard candidate.isValid else {
                    self.statusLabel?.stringValue = "请配合 ⌃ / ⌥ / ⇧ / ⌘ 修饰键，或使用 F 功能键 / 单修饰键"
                    NSSound.beep()
                    return nil
                }
                self.commit(candidate)
                return nil
            }

            if event.type == .flagsChanged,
               let standaloneFlag = CustomShortcut.standaloneLogicalFlag(for: event.keyCode) {
                let allMods = flags.intersection(CustomShortcut.allowedModifierMask.union(.maskSecondaryFn))
                if allMods.contains(standaloneFlag) {
                    self.candidateModifierKeyCode = (allMods == standaloneFlag) ? event.keyCode : nil
                } else if self.candidateModifierKeyCode == event.keyCode {
                    self.candidateModifierKeyCode = nil
                    let candidate = CustomShortcut(keyCode: event.keyCode)
                    if candidate.isValid {
                        self.commit(candidate)
                    }
                }
                return nil
            }
            return event
        }
    }

    private func removeMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        candidateModifierKeyCode = nil
    }

    private func commit(_ shortcut: CustomShortcut) {
        let handler = onCommit
        dismiss()
        handler?(shortcut)
    }

    @objc private func useCodexPreset() {
        commit(.codexDefault)
    }

    @objc private func cancelTapped() {
        dismiss()
    }

    func dismiss() {
        removeMonitor()
        let closingPanel = panel
        panel = nil
        shortcutLabel = nil
        statusLabel = nil
        let closeHandler = onClose
        onCommit = nil
        onClose = nil
        closingPanel?.delegate = nil
        closingPanel?.close()
        if controller.isRecordingShortcut {
            controller.isRecordingShortcut = false
        }
        closeHandler?()
    }

    func windowWillClose(_ notification: Notification) {
        dismiss()
    }

    func windowDidResignKey(_ notification: Notification) {
        dismiss()
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let shortcutRecorder = ShortcutRecorderPanel()
    private var distributedObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    func applicationWillTerminate(_ notification: Notification) {
        shortcutRecorder.dismiss()
        btManager.stopForShutdownOrSleep(reason: "app terminating")
        distributedObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        distributedObservers.removeAll()
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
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
        controller.applyPauseState = {
            applyHIDPauseState()
            configureMouseTap()
            configureKeyboardTap()
        }

        PressSource.migrateModes()
        syncLaunchAtLoginPathIfNeeded()
        controller.refreshDetectedInputMethod(logAlways: true)

        let notifyName = Notification.Name(rawValue: kTISNotifySelectedKeyboardInputSourceChanged as String)
        let tisObserver = DistributedNotificationCenter.default().addObserver(
            forName: notifyName,
            object: nil,
            queue: nil
        ) { _ in
            DispatchQueue.main.async {
                controller.refreshDetectedInputMethod()
            }
        }
        distributedObservers.append(tisObserver)

        let lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { _ in
            controller.isScreenLocked = true
        }
        let unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { _ in
            controller.isScreenLocked = false
        }
        distributedObservers.append(contentsOf: [lockObserver, unlockObserver])

        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            if controller.isDictating || controller.hasPendingAutoSend {
                controller.resetDictationState(reason: "system sleep")
            }
            controller.cancelPendingMouseMultiTap(reason: "system sleep")
            btManager.stopForShutdownOrSleep(reason: "system sleep")
        }
        let wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            btManager.resumeAfterWake()
        }
        let screenSleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            if controller.isDictating || controller.hasPendingAutoSend {
                controller.resetDictationState(reason: "screen sleep")
            }
            controller.cancelPendingMouseMultiTap(reason: "screen sleep")
        }
        let sessionResignObserver = wsCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            controller.isSessionInactive = true
        }
        let sessionActiveObserver = wsCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            controller.isSessionInactive = false
        }
        let appActivateObserver = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { _ in
            controller.cancelPendingMouseMultiTap(reason: "frontmost app switched")
        }
        workspaceObservers.append(contentsOf: [
            sleepObserver, wakeObserver, screenSleepObserver, sessionResignObserver, sessionActiveObserver, appActivateObserver
        ])

        log("STARTING MicAirHotkey v6 (paused: \(controller.isPaused), bt-direct: \(btManager.isEnabled), blackhole: \(btManager.isBlackHoleAvailable), mic: \(PressSource.mic.mode().rawValue), mouse: \(PressSource.mouse.mode().rawValue), multi-tap: \(mouseMultiTapEnabled), selection: \(controller.triggerSelection.rawValue), effective-trigger: \(controller.effectiveTrigger.rawValue), custom: \(controller.customShortcut.displayString), settle: \(controller.settleMs)ms, max-wait: \(controller.maxWaitMs)ms, timeout: \(controller.sessionTimeoutSec)s, log: \(logFilePath))")
        startAccessibilityMonitorIfNeeded()
        configureMouseTap()
        configureKeyboardTap()
        setupHIDManager()
        micMonitor.start()
        btManager.start()
        updateStatusButton()
    }

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }

        let symbolName: String
        let fallbackText: String
        let tooltip: String
        let activeName = controller.effectiveTrigger.displayName

        if controller.isPaused {
            symbolName = "mic.badge.xmark"
            fallbackText = "Mic⏸"
            tooltip = "MicAirHotkey - 已暂停监听（点击菜单恢复）"
        } else if !controller.isDeviceConnected {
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
        let resolvedImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MicAirHotkey")
            ?? (controller.isPaused ? NSImage(systemSymbolName: "pause.circle", accessibilityDescription: "MicAirHotkey") : nil)
        if let baseImage = resolvedImage,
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
        controller.isMenuOpen = true
        rebuildMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        controller.isMenuOpen = false
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let deviceText: String
        if controller.isUSBDeviceConnected {
            deviceText = "设备：\(controller.usbDeviceName)（USB 已连接）"
        } else if controller.isBluetoothConnected {
            deviceText = "设备：\(btManager.connectedDisplayName)"
        } else if btManager.isEnabled && btManager.isConnecting {
            deviceText = "设备：正在连接 Insta360 Mic Air（蓝牙）..."
        } else {
            deviceText = "设备：未连接"
        }
        let deviceItem = NSMenuItem(title: deviceText, action: nil, keyEquivalent: "")
        deviceItem.isEnabled = false
        menu.addItem(deviceItem)

        if controller.isBluetoothConnected {
            let bridgeText = btManager.isAudioBridgeRunning
                ? "音频桥接：BlackHole 2ch（48 kHz LC3）"
                : "⚠️ 未找到 BlackHole 2ch（仅侧键可用）"
            let bridgeItem = NSMenuItem(title: bridgeText, action: nil, keyEquivalent: "")
            bridgeItem.isEnabled = false
            menu.addItem(bridgeItem)
        }

        let stateText: String
        if controller.isPaused {
            stateText = "状态：已暂停监听"
        } else if controller.isDictating {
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

        if !controller.isPaused && !controller.isHIDSeized && !controller.isBluetoothConnected {
            let hidPermItem = NSMenuItem(title: "⚠️ 开启输入监控权限（防止按键调大音量）...", action: #selector(openInputMonitoringSettings), keyEquivalent: "")
            hidPermItem.target = self
            menu.addItem(hidPermItem)
        }

        menu.addItem(NSMenuItem.separator())

        let btDirectItem = NSMenuItem(title: "蓝牙直连模式（免接收器）", action: #selector(toggleBTDirectMode), keyEquivalent: "")
        btDirectItem.target = self
        btDirectItem.state = btManager.isEnabled ? .on : .off
        menu.addItem(btDirectItem)

        if btManager.isEnabled && !controller.isUSBDeviceConnected {
            if controller.isBluetoothConnected {
                let denoiseTitle = btManager.isDenoiseEnabled == true ? "降噪模式（绿灯）" : "降噪模式（蓝灯）"
                let denoiseItem = NSMenuItem(title: denoiseTitle, action: #selector(toggleBTDenoise), keyEquivalent: "")
                denoiseItem.target = self
                denoiseItem.state = btManager.isDenoiseEnabled == true ? .on : .off
                menu.addItem(denoiseItem)

                let ledItem = NSMenuItem(title: "机身指示灯", action: #selector(toggleBTIndicatorLed), keyEquivalent: "")
                ledItem.target = self
                ledItem.state = btManager.isLedEnabled == false ? .off : .on
                menu.addItem(ledItem)

                let discItem = NSMenuItem(title: "断开蓝牙连接", action: #selector(disconnectBluetoothMic), keyEquivalent: "")
                discItem.target = self
                menu.addItem(discItem)
            } else if btManager.hasPairedMicAir {
                let connTitle = btManager.isConnecting ? "正在连接蓝牙..." : "立即连接 Insta360 Mic Air"
                let connItem = NSMenuItem(title: connTitle, action: #selector(connectBluetoothMic), keyEquivalent: "")
                connItem.target = self
                connItem.isEnabled = !btManager.isConnecting
                menu.addItem(connItem)
            } else {
                let hintItem = NSMenuItem(title: "请在系统蓝牙中先配对 Insta360 Mic Air", action: nil, keyEquivalent: "")
                hintItem.isEnabled = false
                menu.addItem(hintItem)
            }
        }

        menu.addItem(NSMenuItem.separator())

        let pauseItem = NSMenuItem(title: "暂停监听", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        pauseItem.state = controller.isPaused ? .on : .off
        menu.addItem(pauseItem)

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

        let customTriggerItem = NSMenuItem(
            title: "固定：自定义快捷键 (\(controller.customShortcut.displayString))",
            action: #selector(selectCustomTrigger),
            keyEquivalent: ""
        )
        customTriggerItem.target = self
        customTriggerItem.state = controller.triggerSelection == .custom ? .on : .off
        menu.addItem(customTriggerItem)

        let recordCustomItem = NSMenuItem(
            title: "设置自定义快捷键...",
            action: #selector(openCustomShortcutRecorder),
            keyEquivalent: ""
        )
        recordCustomItem.target = self
        menu.addItem(recordCustomItem)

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
        choices.addItem(NSMenuItem.separator())
        let multiTapItem = choices.addItem(
            withTitle: "启用多击手势（双击发送 / 三击撤销 ⌘Z）",
            action: #selector(toggleMouseMultiTap),
            keyEquivalent: ""
        )
        multiTapItem.target = self
        multiTapItem.state = mouseMultiTapEnabled ? .on : .off
        multiTapItem.isEnabled = mouseButton != 0
        if !controller.isPaused && mouseButton != 0 && mouseTap == nil {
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

        let diagItem = NSMenuItem(title: "复制诊断摘要", action: #selector(copyDiagnosticSummary), keyEquivalent: "")
        diagItem.target = self
        menu.addItem(diagItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出 MicAirHotkey", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func toggleBTDirectMode() {
        btManager.isEnabled = !btManager.isEnabled
    }

    @objc private func connectBluetoothMic() {
        btManager.connectManually()
    }

    @objc private func disconnectBluetoothMic() {
        btManager.disconnectManually()
    }

    @objc private func toggleBTDenoise() {
        let next = !(btManager.isDenoiseEnabled ?? false)
        btManager.setDenoise(next)
    }

    @objc private func toggleBTIndicatorLed() {
        let next = !(btManager.isLedEnabled ?? true)
        btManager.setIndicatorLed(next)
    }

    @objc private func togglePause() {
        controller.isPaused.toggle()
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

    @objc private func selectCustomTrigger() {
        controller.triggerSelection = .custom
    }

    @objc private func openCustomShortcutRecorder() {
        shortcutRecorder.show(
            current: controller.customShortcut,
            onCommit: { shortcut in
                controller.customShortcut = shortcut
                controller.triggerSelection = .custom
            },
            onClose: {}
        )
    }

    @objc private func selectMouseButton(_ sender: NSMenuItem) {
        mouseButton = normalizedMouseButton(sender.tag)
        UserDefaults.standard.set(mouseButton, forKey: mouseButtonKey)
        controller.cancelPendingMouseMultiTap(reason: "mouse button changed")
        configureMouseTap()
    }

    @objc private func toggleMouseMultiTap() {
        mouseMultiTapEnabled.toggle()
        UserDefaults.standard.set(mouseMultiTapEnabled, forKey: mouseMultiTapDefaultsKey)
        controller.cancelPendingMouseMultiTap(reason: "mouse multi-tap toggled")
        log("CONFIG: Mouse multi-tap \(mouseMultiTapEnabled ? "enabled" : "disabled")")
        configureMouseTap()
    }

    @objc private func toggleAutoDefaultInput() {
        micMonitor.autoDefaultInputEnabled = !micMonitor.autoDefaultInputEnabled
    }

    @objc private func resetStateAction() {
        controller.resetDictationState()
        controller.cancelPendingMouseMultiTap(reason: "manual reset")
    }

    @objc private func toggleLaunchAtLogin() {
        setLaunchAtLoginEnabled(!isLaunchAtLoginEnabled())
    }

    @objc private func openLogFile() {
        NSWorkspace.shared.open(URL(fileURLWithPath: logFilePath))
    }

    @objc private func copyDiagnosticSummary() {
        let summary = controller.diagnosticSummary()
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        pb.setString(summary, forType: .string)
        log("DIAGNOSTIC: Summary copied to local pasteboard")
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openInputMonitoringSettings() {
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeUnknown {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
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

    // CustomShortcut validation & balanced chord synthesis
    let codexShortcut = CustomShortcut.codexDefault
    check(codexShortcut.isValid, "Codex default Ctrl+Opt+D is valid")
    check(!codexShortcut.isStandaloneModifier, "Ctrl+Opt+D is not standalone modifier")
    check(codexShortcut.displayString == "⌃⌥D", "Ctrl+Opt+D display formatting")
    let codexSteps = codexShortcut.chordSteps
    check(codexSteps.count == 6, "Ctrl+Opt+D emits 6 balanced chord steps")
    check(codexSteps.first?.isDown == true && codexSteps.first?.keyCode == 59, "chord starts with Control down")
    check(codexSteps.last?.isDown == false && codexSteps.last?.keyCode == 59 && codexSteps.last?.flags.isEmpty == true, "chord ends with clean Control release")
    check(!CustomShortcut(keyCode: 2).isValid, "bare letter D is rejected")
    check(!CustomShortcut(keyCode: 49).isValid, "bare space is rejected")
    check(!CustomShortcut(keyCode: 57).isValid, "Caps Lock is rejected")
    check(CustomShortcut(keyCode: 61).isValid && CustomShortcut(keyCode: 61).isStandaloneModifier, "standalone Right Option is valid")
    check(CustomShortcut(keyCode: 63).isValid && CustomShortcut(keyCode: 63).isStandaloneModifier, "standalone Fn is valid")
    check(CustomShortcut(keyCode: 96).isValid, "bare F5 is valid")
    check(CustomShortcut(keyCode: 176).isValid, "bare Dictation F5 (176) is valid")
    check(VoiceTrigger.custom(codexShortcut).matchesPhysicalKeyDown(2, activeMods: [.maskControl, .maskAlternate]), "custom chord physical match")
    check(!VoiceTrigger.custom(codexShortcut).matchesPhysicalKeyDown(2, activeMods: [.maskControl]), "custom chord rejects partial modifiers")

    // UserActivityGuard: catches real pointer/keyboard without false-cancelling synthetic keys
    var guardState = UserActivityGuard(pointerStamp: [1, 2, 3])
    check(guardState.detectIntervention(pointerStamp: [1, 2, 3], keyboardStamp: [10, 20], syntheticActive: true, syntheticVersion: 1) == nil, "synthetic window ignores synthetic key changes")
    check(guardState.detectIntervention(pointerStamp: [1, 2, 3], keyboardStamp: [12, 22], syntheticActive: false, syntheticVersion: 2) == nil, "first idle sample establishes keyboard baseline")
    check(guardState.detectIntervention(pointerStamp: [1, 2, 3], keyboardStamp: [12, 22], syntheticActive: false, syntheticVersion: 2) == nil, "unchanged counters allow auto-send")
    check(guardState.detectIntervention(pointerStamp: [1, 2, 3], keyboardStamp: [13, 22], syntheticActive: false, syntheticVersion: 2) == "keyboard activity", "real keyboard input cancels auto-send")
    check(guardState.detectIntervention(pointerStamp: [1, 2, 4], keyboardStamp: [12, 22], syntheticActive: true, syntheticVersion: 3) == "pointer/scroll activity", "pointer/scroll cancels even during synthetic window")

    // MultiTapRecognizer: 1/2/3 tap, 4th tap rejection, hold rejection, and quarantine after interrupt
    var singleTap = MultiTapRecognizer(intervalMs: 320)
    singleTap.update(pressed: true, at: 1000)
    singleTap.update(pressed: false, at: 1080)
    check(singleTap.resolve(at: 1320) == .single, "single tap resolves .single")

    var doubleTap = MultiTapRecognizer(intervalMs: 320)
    doubleTap.update(pressed: true, at: 1000)
    doubleTap.update(pressed: false, at: 1060)
    doubleTap.update(pressed: true, at: 1180)
    doubleTap.update(pressed: false, at: 1240)
    check(doubleTap.resolve(at: 1580) == .double, "double tap resolves .double")

    var tripleTap = MultiTapRecognizer(intervalMs: 320)
    tripleTap.update(pressed: true, at: 1000)
    tripleTap.update(pressed: false, at: 1060)
    tripleTap.update(pressed: true, at: 1180)
    tripleTap.update(pressed: false, at: 1240)
    tripleTap.update(pressed: true, at: 1360)
    tripleTap.update(pressed: false, at: 1420)
    check(tripleTap.resolve(at: 1680) == .triple, "triple tap resolves .triple")

    var quadTap = MultiTapRecognizer(intervalMs: 320)
    for idx in 0..<4 {
        let t = Int64(1000 + idx * 140)
        quadTap.update(pressed: true, at: t)
        quadTap.update(pressed: false, at: t + 50)
    }
    check(quadTap.deadlineMs == nil && quadTap.isBlocked(at: 1600), "4th tap is rejected and quarantined")

    var interruptedTriple = MultiTapRecognizer(intervalMs: 320)
    interruptedTriple.update(pressed: true, at: 1000)
    interruptedTriple.update(pressed: false, at: 1060)
    interruptedTriple.interrupt(at: 1100)
    interruptedTriple.update(pressed: true, at: 1180)
    interruptedTriple.update(pressed: false, at: 1240)
    interruptedTriple.update(pressed: true, at: 1360)
    interruptedTriple.update(pressed: false, at: 1420)
    check(interruptedTriple.deadlineMs == nil && interruptedTriple.resolve(at: 1800) == nil, "interrupted triple tail cannot become double-tap send")

    var longHold = MultiTapRecognizer(intervalMs: 320)
    longHold.update(pressed: true, at: 1000)
    longHold.update(pressed: false, at: 1800)
    check(longHold.deadlineMs == nil && longHold.isBlocked(at: 1900), "long hold >= 700ms is rejected")

    // SingleInstanceLock smoke check in temp directory
    let tempLockDir = NSTemporaryDirectory() + "mic-air-hotkey-selftest-\(getpid())"
    defer { try? FileManager.default.removeItem(atPath: tempLockDir) }
    let lockA = SingleInstanceLock()
    let lockB = SingleInstanceLock()
    check(lockA.acquire(directory: tempLockDir), "first SingleInstanceLock acquires")
    check(!lockB.acquire(directory: tempLockDir), "second SingleInstanceLock is rejected while first holds flock")

    // Bluetooth Direct SPP framing, CRC-16/X-25, LC3 decoder, and lock-free audio ring buffer tests
    check(crc16X25(Data("123456789".utf8)) == 0x906E, "CRC-16/X-25 matches standard vector 0x906E")
    let hostGetFeature = makeMicAirHostPacket(cmd: 0xF3, payload: [0x02, 0x00])
    check(hostGetFeature == [0xFE, 0xEF, 0xFD, 0xF3, 0xFF, 0xFF, 0x02, 0x00, 0x02, 0x00], "host GetAudioFeature packet matches X5 firmware")

    var parser = MicAirSPPParser()
    let rawBtn = Data([0xAA, 0xBB, 0xFC, 0xEF, 0xFD, 0x86, 0xFF, 0x00, 0x03, 0x00, 0x01, 0x00, 0x00])
    let rawBat = Data([0xFC, 0xEF, 0xFD, 0xCE, 0xFF, 0x00, 0x08, 0x00, 0x02, 0x00, 0x63, 0x00, 0x00, 0x00, 0x00, 0x00])
    var stream = Data()
    stream.append(rawBtn)
    stream.append(rawBat)
    let part1 = parser.append(stream.subdata(in: 0..<7))
    let part2 = parser.append(stream.subdata(in: 7..<stream.count))
    check(part1.isEmpty && part2.count == 2, "SPP parser reassembles split chunks with leading noise")
    check(part2.first?.cmd == 0x86 && part2.first?.raw[9] == 0 && part2.first?.raw[10] == 0, "SPP parser extracts 0x86 side button")
    check(part2.last?.cmd == 0xCE && part2.last?.raw[10] == 99, "SPP parser extracts 0xCE battery")

    let ring = mic_air_ring_create()!
    defer { mic_air_ring_destroy(ring) }
    let testIn: [Float] = (0..<1000).map { Float($0) * 0.001 }
    var testOut = [Float](repeating: 0, count: 1000)
    let written = testIn.withUnsafeBufferPointer { mic_air_ring_write(ring, $0.baseAddress, 1000) }
    check(written == 1000 && mic_air_ring_available(ring) == 1000, "ring buffer writes 1000 samples")
    let trimmed = mic_air_ring_trim_to(ring, 600, 400)
    check(trimmed == 600 && mic_air_ring_available(ring) == 400, "ring buffer trims excess to target fill")
    let readCount = testOut.withUnsafeMutableBufferPointer { mic_air_ring_read(ring, $0.baseAddress, 400) }
    check(readCount == 400 && abs(testOut[0] - 0.6) < 0.0001 && abs(testOut[399] - 0.999) < 0.0001, "ring buffer reads trimmed tail accurately")

    let lc3Test = MicAirLC3Decoder()
    mic_air_ring_reset(ring)
    check(lc3Test.isReady && lc3Test.decode(framePtr: nil, byteCount: 0, into: ring) && mic_air_ring_available(ring) == UInt32(micAirLC3FrameSamples), "LC3 48kHz/10ms decoder initializes and produces 480 samples")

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
    testUndo: Bool,
    selfTest: Bool
) {
    var settleMs = 280
    var maxWaitMs = 8000
    var timeoutSec = 180
    var testTrigger: VoiceTrigger?
    var testReturn = false
    var testUndo = false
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
                log("WARN: Invalid --max-wait-ms argument, using default 8000ms")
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
        case "--test-custom":
            testTrigger = .custom(controller.customShortcut)
        case "--test-return":
            testReturn = true
        case "--test-undo":
            testUndo = true
        case "--self-test":
            selfTest = true
        default:
            if !args[i].hasPrefix("-psn_") {
                log("WARN: Unknown argument '\(args[i])'")
            }
        }
        i += 1
    }
    return (settleMs, maxWaitMs, timeoutSec, testTrigger, testReturn, testUndo, selfTest)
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

if config.testUndo {
    log("TEST: Sending Undo (Cmd+Z) key")
    sendUndoShortcut(synchronous: true)
    exit(0)
}

private let singleInstanceLock = SingleInstanceLock()
if !singleInstanceLock.acquire() {
    let currentPID = ProcessInfo.processInfo.processIdentifier
    let pids = Bundle.main.bundleIdentifier.map { bundleID in
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID }
            .map { String($0.processIdentifier) }
            .joined(separator: ",")
    } ?? ""
    log("EXIT: Another MicAirHotkey instance already holds instance lock\(pids.isEmpty ? "" : " (PID=\(pids))")")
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
