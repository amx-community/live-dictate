import Foundation

/// The dictation trigger. Pure data (keycodes from HIToolbox/Events.h); the
/// CGEventTap that watches it lives in the app.
public enum Hotkey: Equatable, Hashable, Sendable {
    case function(name: String, keycode: Int64)  // F1…F19, swallowed by the tap
    case rightOptionTap  // observed only; stays a real ⌥ for everything else
    case rightCommandTap  // observed only

    /// F12: a key that few apps bind by default. Applies only when no
    /// hotkey is stored in UserDefaults.
    public static let `default` = Hotkey.function(name: "F12", keycode: 111)

    public static let functionKeys: [Hotkey] = [
        ("F1", 122), ("F2", 120), ("F3", 99), ("F4", 118), ("F5", 96), ("F6", 97), ("F7", 98), ("F8", 100),
        ("F9", 101), ("F10", 109), ("F11", 103), ("F12", 111), ("F13", 105), ("F14", 107), ("F15", 113),
        ("F16", 106), ("F17", 64), ("F18", 79), ("F19", 80),
    ].map { Hotkey.function(name: $0.0, keycode: Int64($0.1)) }

    public static let all: [Hotkey] = functionKeys + [.rightOptionTap, .rightCommandTap]

    public static let rightOptionKeycode: Int64 = 61
    public static let rightCommandKeycode: Int64 = 54

    /// Device-dependent modifier bits of `CGEventFlags` (IOKit's
    /// NX_DEVICE*KEYMASK), one per physical key: left ⌃ 0x01, left ⇧ 0x02,
    /// right ⇧ 0x04, left ⌘ 0x08, right ⌘ 0x10, left ⌥ 0x20, right ⌥ 0x40,
    /// right ⌃ 0x2000. The device-independent `.maskCommand` cannot tell left ⌘
    /// from right ⌘.
    public static let rightCommandDeviceMask: UInt64 = 0x10
    public static let rightOptionDeviceMask: UInt64 = 0x40

    /// Stable id for UserDefaults ("F12", "RightOptionTap", "RightCommandTap").
    public var id: String {
        switch self {
        case .function(let name, _): return name
        case .rightOptionTap: return "RightOptionTap"
        case .rightCommandTap: return "RightCommandTap"
        }
    }

    public var label: String {
        switch self {
        case .function(let name, _): return name
        case .rightOptionTap: return "Right Option (⌥) tap"
        case .rightCommandTap: return "Right Command (⌘) tap"
        }
    }

    /// Unknown ids fall back to the default rather than leaving no trigger.
    public init(id: String) {
        self = Hotkey.all.first { $0.id.caseInsensitiveCompare(id) == .orderedSame } ?? .default
    }

    public var functionKeycode: Int64? {
        if case .function(_, let code) = self { return code }
        return nil
    }

    /// A modifier hotkey's device bit in `CGEventFlags`.
    public var modifierDeviceMask: UInt64? {
        switch self {
        case .rightOptionTap: return Self.rightOptionDeviceMask
        case .rightCommandTap: return Self.rightCommandDeviceMask
        default: return nil
        }
    }

    /// Whether a modifier hotkey is down by an event's flags (`CGEventFlags.rawValue`);
    /// nil for an F-key.
    public func isDown(flags: UInt64) -> Bool? {
        modifierDeviceMask.map { flags & $0 != 0 }
    }

    public var modifierKeycode: Int64? {
        switch self {
        case .rightOptionTap: return Self.rightOptionKeycode
        case .rightCommandTap: return Self.rightCommandKeycode
        default: return nil
        }
    }
}

public enum TriggerMode: String, CaseIterable, Sendable {
    case toggle  // press once to start, again to stop
    case hold  // push-to-talk: record while the key is held
}

/// Whether the hotkey is down, and what that means, from the key's real state.
///
/// The state always comes from the system, never from toggling: a modifier's
/// device-dependent bit in the event's flags (`Hotkey.isDown(flags:)`), an F-key's
/// keyDown/keyUp. A key held down when the tap is installed or re-enabled (the
/// app launched with Right ⌘ held) is ignored until it is released, and that
/// release does nothing; a key-up lost while the tap was off is caught when the
/// tap comes back (`sync`). Toggling instead inverts hold-to-talk for the rest
/// of the run after one missed event.
///
/// Outputs per kind:
/// - an F-key: `.press` on down and `.release` on up in both modes (the app
///   toggles on press in toggle mode);
/// - a modifier: in hold mode the same; in toggle mode `.press` only on a clean
///   solo tap (no other input while it was down, released within
///   `tapMaxSeconds`), so the modifier keeps working in shortcuts.
/// Pure, so tested.
public struct HotkeyState: Sendable {
    public enum Kind: Sendable { case function, modifier }
    public enum Output: Equatable, Sendable { case none, press, release }
    public static let tapMaxSeconds = 0.4

    public let kind: Kind
    public let mode: TriggerMode
    /// Down as far as a press of ours goes (a key held at start is not).
    public private(set) var isDown = false
    /// Held down when we started watching it: ignored until it is released.
    public private(set) var heldAtStart = false
    private var otherSincePress = false
    private var pressedAt = 0.0

    public init(kind: Kind, mode: TriggerMode) {
        self.kind = kind
        self.mode = mode
    }

    public init(hotkey: Hotkey, mode: TriggerMode) {
        self.init(kind: hotkey.modifierKeycode == nil ? .function : .modifier, mode: mode)
    }

    /// An event of the key itself (for a modifier its own flagsChanged, see
    /// `route`) says whether it is down now. Repeats of the same state change nothing.
    public mutating func key(down: Bool, at time: Double) -> Output {
        if heldAtStart {
            if !down { heldAtStart = false }  // that release is not ours
            return .none
        }
        guard down != isDown else { return .none }
        isDown = down
        if down {
            otherSincePress = false
            pressedAt = time
            return kind == .modifier && mode == .toggle ? .none : .press
        }
        guard kind == .modifier && mode == .toggle else { return .release }
        let dt = time - pressedAt
        return !otherSincePress && dt >= 0 && dt <= Self.tapMaxSeconds ? .press : .none
    }

    /// The key's state read from the system when the tap is installed or
    /// re-enabled (events may have gone by unseen). Down but not ours: held at
    /// start, ignored until released. Up but we think down: its key-up was lost;
    /// a hold ends (`.release`), a toggle tap in progress is forgotten.
    public mutating func sync(down: Bool) -> Output {
        if down {
            if !isDown { heldAtStart = true }
            return .none
        }
        heldAtStart = false
        guard isDown else { return .none }
        isDown = false
        return kind == .modifier && mode == .toggle ? .none : .release
    }

    /// Any other key, modifier or mouse activity: a combo, not a lone tap.
    public mutating func otherInput() {
        if isDown { otherSincePress = true }
    }

    /// What a flagsChanged event means for a modifier hotkey.
    public enum FlagsChange: Equatable, Sendable {
        /// The hotkey's own event: its device bit says whether it is down.
        case key(down: Bool)
        /// Another modifier: input that makes a toggle tap a combo; the hotkey's
        /// state is not read from it.
        case other
    }

    /// Routes a flagsChanged event (`keycode`, `CGEventFlags.rawValue`) for
    /// `hotkey`; nil for an F-key hotkey. Only the key's own event is trusted
    /// for its bit: a flagsChanged posted by another process (a Shift from
    /// Keyboard Maestro or a password manager's auto-type) may carry device
    /// bits that do not match the hardware — without Right ⌘'s bit while it is
    /// held (a false release), or with it on a Shift-up (a false press). A
    /// transition missed while the tap was off is caught by `sync` instead.
    public static func route(flagsChangedKeycode keycode: Int64, flags: UInt64, hotkey: Hotkey) -> FlagsChange? {
        guard let mod = hotkey.modifierKeycode, let down = hotkey.isDown(flags: flags) else { return nil }
        return keycode == mod ? .key(down: down) : .other
    }
}
