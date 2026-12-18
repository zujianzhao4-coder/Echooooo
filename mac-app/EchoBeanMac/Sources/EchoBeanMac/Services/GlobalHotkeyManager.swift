import Carbon.HIToolbox
import Foundation
import os

enum GlobalHotkeyAction: UInt32, CaseIterable, Hashable, Sendable {
    case toggleRecording = 1
    case quickClip = 2
    case askMemory = 3
    case toggleFloatingHUD = 4

    var keyCode: UInt32 {
        switch self {
        case .toggleRecording: return UInt32(kVK_ANSI_R)
        case .quickClip: return UInt32(kVK_ANSI_V)
        case .askMemory: return UInt32(kVK_ANSI_K)
        case .toggleFloatingHUD: return UInt32(kVK_ANSI_E)
        }
    }

    var modifiers: UInt32 {
        UInt32(cmdKey | shiftKey)
    }

    var shortcutLabel: String {
        switch self {
        case .toggleRecording: return "⌘⇧R"
        case .quickClip: return "⌘⇧V"
        case .askMemory: return "⌘⇧K"
        case .toggleFloatingHUD: return "⌘⇧E"
        }
    }
}

/// Zero-TCC, zero-entitlement system-wide Carbon global hotkey manager (`RegisterEventHotKey`).
/// Gracefully skips any key combination already claimed by another app and guarantees
/// deterministic Carbon handler teardown on both `unregisterAll()` and `deinit`.
@MainActor
final class GlobalHotkeyManager: ObservableObject {
    @Published private(set) var activeActions: Set<GlobalHotkeyAction> = []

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

    func registerAll(handler: @escaping (GlobalHotkeyAction) -> Void) {
        unregisterAll()
        actionHandler = handler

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
            return
        }

        var newlyRegistered: [GlobalHotkeyAction: EventHotKeyRef] = [:]
        var succeeded = Set<GlobalHotkeyAction>()
        for action in GlobalHotkeyAction.allCases {
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            let regStatus = RegisterEventHotKey(
                action.keyCode,
                action.modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if regStatus == noErr, let ref {
                newlyRegistered[action] = ref
                succeeded.insert(action)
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
    }

    func unregisterAll() {
        Self.teardownCarbonHandles(carbonState)
        activeActions = []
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
