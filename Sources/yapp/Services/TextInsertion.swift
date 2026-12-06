import AppKit
import ApplicationServices

@MainActor
final class TextInsertion {
    struct Target {
        let processID: pid_t
        let element: AXUIElement
        var app = "unknown"
        var role = "unknown"
        /// Controlled metadata for diagnostics: the target app's bundle ID and AX role, never content.
        var fields: [String: String] { ["target_app": app, "target_role": role] }
    }

    static var allowed: Bool { AXIsProcessTrusted() }

    static func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// What has keyboard focus when the shortcut is pressed: a text field yapp can paste into,
    /// or why there isn't one. Every app goes through the same check.
    enum Focus {
        case field(Target)
        case none(reason: String, app: String, role: String)
    }

    /// Text roles that accept typing. Web pages, Electron apps, and native apps all report editable
    /// text with one of these, or mark it with an editable ancestor (see `isEditable`).
    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    /// Upper bound for one Accessibility query, so an unresponsive app can't stall the shortcut.
    private static let queryTimeout: Float = 0.25

    static func focusedField() -> Focus {
        guard allowed else { return .none(reason: "accessibility_missing", app: "none", role: "none") }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return .none(reason: "no_frontmost_app", app: "none", role: "none")
        }
        let bundle = app.bundleIdentifier ?? "unknown"
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return .none(reason: "yapp_frontmost", app: bundle, role: "none")
        }
        exposeAccessibility(of: app)
        guard let element = focusedElement(of: app.processIdentifier) else {
            return .none(reason: "no_focused_element", app: bundle, role: "none")
        }
        let role = string(element, kAXRoleAttribute)
        let subrole = string(element, kAXSubroleAttribute)
        let label = [role, subrole].compactMap { $0 }.joined(separator: "/")
        guard subrole != "AXSecureTextField" else { return .none(reason: "secure_field", app: bundle, role: label) }
        guard isEditable(element, role: role, subrole: subrole) else {
            return .none(reason: "not_editable", app: bundle, role: label.isEmpty ? "unknown" : label)
        }
        return .field(Target(processID: app.processIdentifier, element: element, app: bundle, role: label))
    }

    /// The focused element of the app with this process ID. Asks the app first, then the system,
    /// which some apps answer when they don't answer the app-level question.
    private static func focusedElement(of processID: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(application, queryTimeout)
        if let element = element(application, kAXFocusedUIElementAttribute) { return element }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, queryTimeout)
        guard let element = element(system, kAXFocusedUIElementAttribute) else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == processID else { return nil }
        return element
    }

    /// Native text views report a text role. Web pages (Safari, Chrome, Electron) mark editable
    /// content with an editable ancestor. Custom text views that use another role still expose a
    /// settable value together with a text selection.
    private static func isEditable(_ element: AXUIElement, role: String?, subrole: String?) -> Bool {
        if let role, textRoles.contains(role) { return true }
        if let subrole, textRoles.contains(subrole) { return true }
        var ancestor: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditableAncestor" as CFString, &ancestor) == .success, ancestor != nil {
            return true
        }
        var settable: DarwinBoolean = false
        var range: CFTypeRef?
        return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
            && AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success
    }

    /// Electron apps (Slack, VS Code, Discord…) only build their accessibility tree when asked; until
    /// then they report no focused field. Ask each app once, when it comes to the front, so its tree
    /// is ready by the time the shortcut is pressed. Other apps ignore the request.
    /// (AXEnhancedUserInterface would do the same for more apps but breaks window managers.)
    private static var exposed: [pid_t: TimeInterval] = [:]
    private static var activationObserver: NSObjectProtocol?

    static func watchFrontmostApps() {
        guard activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { if let app { exposeAccessibility(of: app) } }
        }
        if let app = NSWorkspace.shared.frontmostApplication { exposeAccessibility(of: app) }
    }

    private static func exposeAccessibility(of app: NSRunningApplication) {
        let processID = app.processIdentifier
        guard allowed, processID != ProcessInfo.processInfo.processIdentifier, exposed[processID] == nil else { return }
        exposed[processID] = ProcessInfo.processInfo.systemUptime
        if exposed.count > 200 { exposed = exposed.filter { NSRunningApplication(processIdentifier: $0.key) != nil } }
        let application = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(application, queryTimeout)
        _ = AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    /// True when the front app was only just asked to build its accessibility tree, so a missing
    /// field may still be on its way.
    static var frontmostAppJustExposed: Bool {
        guard let processID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let when = exposed[processID] else { return false }
        return ProcessInfo.processInfo.systemUptime - when < 1
    }

    static func stillFocused(_ target: Target) -> Bool {
        guard allowed, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processID,
              let current = focusedElement(of: target.processID) else { return false }
        return CFEqual(current, target.element)
    }

    private static func element(_ owner: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(owner, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    // Return nil after sending Paste, or an explanatory status if insertion is unsafe or unavailable.
    // Never paste into a field/app the user switched to during transcription.
    static func insert(_ text: String, into target: Target?, dictation: UUID? = nil) async -> String? {
        let text = DictationText.clean(text)
        func log(_ outcome: String, _ extra: [String: String] = [:]) {
            Self.log(outcome, dictation: dictation, fields: (target?.fields ?? [:]).merging(["chars": String(text.count)]) { $1 }.merging(extra) { $1 })
        }
        guard !text.isEmpty else { log("empty_text"); return "No speech detected" }
        guard allowed else { log("accessibility_missing"); return "Accessibility is off" }
        guard let target, stillFocused(target) else { log(target == nil ? "no_safe_target" : "focus_changed"); return "Input focus changed" }
        // AXSelectedText writes can report success without producing editor
        // input events (notably in web/Electron editors). Use the normal Paste
        // command so the target app handles text through its regular input path.
        // Restore every clipboard type unless the user copies something meanwhile.
        let clipboard = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] = (clipboard.pasteboardItems ?? []).map { item in
            var data: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { if let value = item.data(forType: type) { data[type] = value } }
            return data
        }
        guard stillFocused(target),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else {
            log("focus_or_event_unavailable")
            return "Could not insert"
        }
        clipboard.clearContents()
        clipboard.setString(text, forType: .string)
        let revision = clipboard.changeCount
        down.flags = .maskCommand
        up.flags = .maskCommand
        guard stillFocused(target) else {
            log("focus_changed", ["clipboard": restoreClipboard(saved, ifUnchanged: revision)])
            return "Input focus changed"
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(350))
        // Focus after paste distinguishes "app swallowed/duplicated it" from "focus moved away".
        log("paste_dispatched", ["clipboard": restoreClipboard(saved, ifUnchanged: revision),
                                 "focus_after": String(stillFocused(target))])
        return nil
    }

    private static func log(_ outcome: String, dictation: UUID?, fields: [String: String]) {
        Diagnostics.shared.record("insertion.result", category: "Insertion", dictation: dictation, fields: fields.merging(["outcome": outcome]) { $1 })
    }

    /// Returns a diagnostics label: restored, changed_meanwhile (left alone), or was_empty.
    private static func restoreClipboard(_ saved: [[NSPasteboard.PasteboardType: Data]], ifUnchanged revision: Int) -> String {
        let clipboard = NSPasteboard.general
        guard clipboard.changeCount == revision else { return "changed_meanwhile" }
        clipboard.clearContents()
        let items = saved.map { values in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { clipboard.writeObjects(items) }
        return items.isEmpty ? "was_empty" : "restored"
    }
}
