import AppKit
import ApplicationServices
import Carbon.HIToolbox
import LiveDictateCore

/// The focused text element of the frontmost app, through Accessibility: what
/// the no-streaming indicator needs to prove that a Delete removes our «🎤» and
/// nothing of the user's (DictationIndicator).
///
/// What this can verify depends on the app's Accessibility support: native
/// Cocoa text (NSTextField/NSTextView: TextEdit, Notes' editor, Mail's compose
/// window, Messages, Safari and Chrome text fields) report a text role, their
/// value and the selected range; many Electron and terminal apps report no
/// caret or no text, and then nothing is deleted there (and, once reading back
/// failed in an app, no indicator is typed in it for the rest of the session).
/// None of this was tried against real apps by the build that added it: it is
/// written against the documented attributes.
///
/// These calls run on the main thread (with the event tap): every one has a
/// messaging timeout of `timeout` (the system-wide element's sets the default,
/// and each element gets it too), so a hung or busy app (a beachball, Xcode
/// indexing) costs at most that per call instead of ~6 s — and a timeout reads
/// as "cannot tell": no indicator, no Delete.
enum FocusedText {
    /// Seconds an Accessibility call may wait for the target app.
    static let timeout: Float = 0.25

    /// The system-wide default timeout, set once.
    private static let configured: Void = {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), timeout)
    }()
    /// Secure Event Input is on: keystrokes do not reach the event tap (a password
    /// field, iTerm2's Secure Keyboard Entry, a sudo prompt in Terminal).
    static var secureInputOn: Bool { IsSecureEventInputEnabled() }

    /// The focused UI element of the app with `pid`.
    static func focusedElement(pid: pid_t) -> AXUIElement? {
        _ = configured
        guard pid > 0 else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let element = v as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    /// The app did not answer in time (or is gone): stop asking it.
    private static func unresponsive(_ error: AXError) -> Bool {
        error == .cannotComplete || error == .invalidUIElement || error == .notImplemented
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        stringResult(element, attribute).value
    }

    private static func stringResult(_ element: AXUIElement, _ attribute: String) -> (value: String?, error: AXError) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (error == .success ? value as? String : nil, error)
    }

    /// Roles and booleans about `element` (never its text); nil when the app does not
    /// answer. Whether it has text is asked through the character count only — never by
    /// copying the value, which in a terminal is the whole scrollback.
    static func info(_ element: AXUIElement) -> ElementInfo? {
        let role = stringResult(element, kAXRoleAttribute)
        if unresponsive(role.error) { return nil }
        let subrole = string(element, kAXSubroleAttribute)
        var count: CFTypeRef?
        let hasString = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success
        var settable: DarwinBoolean = false
        let settableOK = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success
        return ElementInfo(role: role.value, subrole: subrole, hasStringValue: hasString,
                           hasSelectedRange: selectedRange(element) != nil, valueSettable: settableOK && settable.boolValue)
    }

    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"]

    /// An editable text element: a text field, area, combo or search field, or an
    /// element whose value can be set and that has a selection range. Never a
    /// secure (password) field.
    static func isEditableText(_ element: AXUIElement) -> Bool {
        let role = stringResult(element, kAXRoleAttribute)
        if unresponsive(role.error) { return false }  // timed out: cannot tell, so no
        if string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { return false }
        if let r = role.value, textRoles.contains(r) { return true }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
              settable.boolValue else { return false }
        return selectedRange(element) != nil
    }

    static func selectedRange(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    /// The caret (a UTF-16 offset, nothing selected) and whether `text` is right
    /// before it; nil when the element does not tell.
    static func caret(_ element: AXUIElement, endingWith text: String) -> (location: Int, endsWith: Bool)? {
        guard let range = selectedRange(element), range.length == 0, range.location >= 0 else { return nil }
        guard let before = textBefore(element, caret: range.location, units: text.utf16.count) else {
            return range.location < text.utf16.count ? (range.location, false) : nil
        }
        return (range.location, before == text)
    }

    /// The text before the caret ends with `text` (nothing selected); nil when the
    /// element does not tell.
    static func textBeforeCaretEnds(with text: String, in element: AXUIElement) -> Bool? {
        guard let range = selectedRange(element), range.length == 0, range.location >= 0 else { return nil }
        guard range.location >= text.utf16.count else { return false }
        return textBefore(element, caret: range.location, units: text.utf16.count).map { $0 == text }
    }

    /// The `units` UTF-16 units before `caret`.
    private static func textBefore(_ element: AXUIElement, caret: Int, units: Int) -> String? {
        guard caret >= units else { return nil }
        let range = CFRange(location: caret, length: 0)
        // The characters before the caret: the parameterized attribute first (no
        // whole-document copy), else the value.
        var r = CFRange(location: range.location - units, length: units)
        if let param = AXValueCreate(.cfRange, &r) {
            var value: CFTypeRef?
            let error = AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, param, &value)
            if error == .success, let s = value as? String { return s }
            if unresponsive(error) { return nil }
        }
        // The whole value: only from callers that never ask a terminal (its value is the
        // scrollback): the no-streaming indicator (no caret reads in a terminal: the terminal rule) and the phrase
        // fix's text check (skipped for terminals).
        if let whole = string(element, kAXValueAttribute) as NSString?, range.location <= whole.length {
            return whole.substring(with: NSRange(location: range.location - units, length: units))
        }
        return nil
    }
}
