import Carbon
import Foundation
import os

@MainActor
public final class HotkeyManager {
    public var onTrigger: (() -> Void)?
    public var onStatusChange: ((Bool, String) -> Void)?

    public private(set) var isAvailable: Bool = false
    public private(set) var shortcutDisplay: String = "Cmd+Shift+A"
    public private(set) var statusMessage: String = "Hotkey unavailable: use menu bar"

    private nonisolated(unsafe) var hotKeyRef: EventHotKeyRef?
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private let registrationID: UInt

    private final class WeakBox: @unchecked Sendable {
        weak var manager: HotkeyManager?
        init(_ manager: HotkeyManager) {
            self.manager = manager
        }
    }

    private struct RegistryState: @unchecked Sendable {
        var nextID: UInt = 1
        var entries: [UInt: WeakBox] = [:]
    }

    private nonisolated static let registryLock = OSAllocatedUnfairLock<RegistryState>(initialState: RegistryState())
    private static let hotKeySignature: OSType = 0x5254434C // 'RTCL'
    private static let hotKeyIdentifier: UInt32 = 1

    public init() {
        self.registrationID = Self.registryLock.withLock { state in
            let id = state.nextID
            state.nextID &+= 1
            return id
        }
        Self.registryLock.withLock { state in
            state.entries[registrationID] = WeakBox(self)
        }
    }

    deinit {
        let id = registrationID
        Self.registryLock.withLock { state in
            _ = state.entries.removeValue(forKey: id)
        }
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    @discardableResult
    public func registerDefaultHotkey() -> Bool {
        unregister()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = UnsafeMutableRawPointer(bitPattern: registrationID)
        var installedHandler: EventHandlerRef?
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.carbonHotKeyCallback,
            1,
            &eventSpec,
            userData,
            &installedHandler
        )

        guard handlerStatus == noErr, let installedHandler else {
            let msg = "Hotkey unavailable: use menu bar"
            markUnavailable(message: msg, osStatus: handlerStatus)
            return false
        }
        self.eventHandlerRef = installedHandler

        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyIdentifier)
        var registeredRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_A),
            UInt32(cmdKey | shiftKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &registeredRef
        )

        guard registerStatus == noErr, let registeredRef else {
            RemoveEventHandler(installedHandler)
            self.eventHandlerRef = nil
            let msg = "Hotkey unavailable: use menu bar"
            markUnavailable(message: msg, osStatus: registerStatus)
            return false
        }

        self.hotKeyRef = registeredRef
        self.isAvailable = true
        self.statusMessage = "Shortcut \(shortcutDisplay) active"
        onStatusChange?(true, statusMessage)
        return true
    }

    public func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func markUnavailable(message: String, osStatus: OSStatus) {
        self.isAvailable = false
        self.statusMessage = message
        let logLine = "reticle: Carbon RegisterEventHotKey failed (OSStatus \(osStatus)); \(message)\n"
        if let data = logLine.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
        onStatusChange?(false, message)
    }

    private func handleCarbonHotKeyTriggered() {
        onTrigger?()
    }

    private static let carbonHotKeyCallback: EventHandlerUPP = { _, eventRef, userData in
        guard let eventRef, let userData else {
            return OSStatus(eventNotHandledErr)
        }

        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            eventRef,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )

        guard status == noErr,
              hotKeyID.signature == HotkeyManager.hotKeySignature,
              hotKeyID.id == HotkeyManager.hotKeyIdentifier else {
            return OSStatus(eventNotHandledErr)
        }

        let targetID = UInt(bitPattern: userData)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let manager = HotkeyManager.registryLock.withLock { state in
                    state.entries[targetID]?.manager
                }
                manager?.handleCarbonHotKeyTriggered()
            }
        }
        return noErr
    }
}
