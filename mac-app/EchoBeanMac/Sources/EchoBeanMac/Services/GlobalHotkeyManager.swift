import Carbon.HIToolbox
import Foundation
import os
import SwiftUI

enum GlobalHotkeyPreset: String, CaseIterable, Identifiable, Sendable {
    case controlOption = "control_option"
    case commandShift = "command_shift"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .controlOption:
            return "推荐无冲突组合 (⌃⌥R / V / K / E)"
        case .commandShift:
            return "传统组合 (⌘⇧R / V / K / E)"
        }
    }

    var shortLabel: String {
        switch self {
        case .controlOption: return "⌃⌥"
        case .commandShift: return "⌘⇧"
        }
    }

    var carbonModifiers: UInt32 {
        switch self {
        case .controlOption:
            return UInt32(controlKey | optionKey)
        case .commandShift:
            return UInt32(cmdKey | shiftKey)
        }
    }

    var swiftUIEventModifiers: SwiftUI.EventModifiers {
        switch self {
        case .controlOption:
            return [.control, .option]
        case .commandShift:
            return [.command, .shift]
        }
    }
}

enum GlobalHotkeyAction: UInt32, CaseIterable, Hashable, Sendable, Identifiable {
    case toggleRecording = 1
    case quickClip = 2
    case askMemory = 3
    case toggleFloatingHUD = 4

    var id: UInt32 { rawValue }

    var keyCode: UInt32 {
        switch self {
        case .toggleRecording: return UInt32(kVK_ANSI_R)
        case .quickClip: return UInt32(kVK_ANSI_V)
        case .askMemory: return UInt32(kVK_ANSI_K)
        case .toggleFloatingHUD: return UInt32(kVK_ANSI_E)
        }
    }

    var keyEquivalentCharacter: KeyEquivalent {
        switch self {
        case .toggleRecording: return "r"
        case .quickClip: return "v"
        case .askMemory: return "k"
        case .toggleFloatingHUD: return "e"
        }
    }

    var keyLetter: String {
        switch self {
        case .toggleRecording: return "R"
        case .quickClip: return "V"
        case .askMemory: return "K"
        case .toggleFloatingHUD: return "E"
        }
    }

    var displayName: String {
        switch self {
        case .toggleRecording: return "开始 / 停止录音"
        case .quickClip: return "剪贴板链接收录"
        case .askMemory: return "问问过去的自己"
        case .toggleFloatingHUD: return "显示 / 隐藏悬浮胶囊"
        }
    }

    func modifiers(for preset: GlobalHotkeyPreset) -> UInt32 {
        preset.carbonModifiers
    }

    func shortcutLabel(for preset: GlobalHotkeyPreset) -> String {
        "\(preset.shortLabel)\(keyLetter)"
    }

    var shortcutLabel: String {
        shortcutLabel(for: .controlOption)
    }
}

/// Zero-TCC, zero-entitlement system-wide Carbon global hotkey manager (`RegisterEventHotKey`).
/// Gracefully reports any key combination already claimed by another app and guarantees
/// deterministic Carbon handler teardown on both `unregisterAll()` and `deinit`.
@MainActor
final class GlobalHotkeyManager: ObservableObject {
    @Published private(set) var activeActions: Set<GlobalHotkeyAction> = []
    @Published private(set) var failedActions: [GlobalHotkeyAction] = []
    @Published private(set) var activePreset: GlobalHotkeyPreset = .controlOption
    @Published private(set) var isEnabled: Bool = true

    nonisolated static let signature: OSType = 0x4543484F // 'ECHO'

    private struct CarbonHandles: @unchecked Sendable {
        var registeredRefs: [GlobalHotkeyAction: EventHotKeyRef] = [:]
        var eventHandlerRef: EventHandlerRef?
    }

    private let carbonState = OSAllocatedUnfairLock<CarbonHandles>(initialState: CarbonHandles())
    private var actionHandler: ((GlobalHotkeyAction) -> Void)?

    deinit {
        Self.teardownCarbonHandles(carbonState)
    }

    func registerAll(
        enabled: Bool = true,
        preset: GlobalHotkeyPreset = .controlOption,
        handler: @escaping (GlobalHotkeyAction) -> Void
    ) {
        unregisterAll()
        isEnabled = enabled
        activePreset = preset
        actionHandler = handler

        guard enabled else {
            return
        }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        var installedHandlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef, let userData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hotKeyID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard paramStatus == noErr, hotKeyID.signature == GlobalHotkeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                let rawID = hotKeyID.id
                Task { @MainActor [weak manager] in
                    manager?.dispatchHotKey(rawID: rawID)
                }
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &installedHandlerRef
        )

        guard installStatus == noErr, let installedHandlerRef else {
            failedActions = Array(GlobalHotkeyAction.allCases)
            return
        }

        var newlyRegistered: [GlobalHotkeyAction: EventHotKeyRef] = [:]
        var succeeded = Set<GlobalHotkeyAction>()
        var failed: [GlobalHotkeyAction] = []
        for action in GlobalHotkeyAction.allCases {
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            let regStatus = RegisterEventHotKey(
                action.keyCode,
                action.modifiers(for: preset),
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if regStatus == noErr, let ref {
                newlyRegistered[action] = ref
                succeeded.insert(action)
            } else {
                failed.append(action)
            }
        }

        let updatedHandles = CarbonHandles(
            registeredRefs: newlyRegistered,
            eventHandlerRef: installedHandlerRef
        )
        carbonState.withLock { state in
            state = updatedHandles
        }
        activeActions = succeeded
        failedActions = failed
    }

    func unregisterAll() {
        Self.teardownCarbonHandles(carbonState)
        activeActions = []
        failedActions = []
        actionHandler = nil
    }

    nonisolated private static func teardownCarbonHandles(_ lock: OSAllocatedUnfairLock<CarbonHandles>) {
        let snapshot = lock.withLock { state -> CarbonHandles in
            let current = state
            state.registeredRefs.removeAll()
            state.eventHandlerRef = nil
            return current
        }
        for ref in snapshot.registeredRefs.values {
            UnregisterEventHotKey(ref)
        }
        if let handlerRef = snapshot.eventHandlerRef {
            RemoveEventHandler(handlerRef)
        }
    }

    private func dispatchHotKey(rawID: UInt32) {
        guard let action = GlobalHotkeyAction(rawValue: rawID) else { return }
        actionHandler?(action)
    }
}
