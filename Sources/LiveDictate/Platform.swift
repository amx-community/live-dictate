import AVFoundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox  // kVK_Delete
import LiveDictateCore
import Foundation

func log(_ message: String) {
    NSLog("live-dictate: %@", message)
}

// MARK: - Typing (synthetic key events carrying Unicode text)

enum Typer {
    /// Types `text` into the focused app with synthetic key events carrying the
    /// string (CGEventKeyboardSetUnicodeString), 16 UTF-16 units per event. The
    /// events carry virtual key code 0 (the key that is "A" on a US layout):
    /// apps read the attached string, as with every app that types this way; one
    /// that looked at the key code alone would see "a" (none known; not changed).
    /// Flags are cleared so a held modifier (hold-to-talk on ⌥/⌘) cannot turn
    /// the text into shortcuts.
    static func type(_ text: String) {
        guard !text.isEmpty else { return }
        for chunk in utf16Chunks(text) {
            chunk.withUnsafeBufferPointer { buf in
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                    event.post(tap: .cghidEventTap)
                }
            }
        }
    }

    /// Presses Delete (⌫ — kVK_Delete, the Backspace key; not Forward Delete ⌦)
    /// `count` times: erases `count` characters before the caret. Callers count
    /// in Characters (grapheme clusters), assuming one Delete removes one
    /// cluster, as NSTextView-based fields do (see PhraseLedger). Flags are
    /// cleared for the same reason as in `type`: with ⌥ held (hold-to-talk on
    /// Right ⌥) a plain Delete would become ⌥⌫, which deletes a whole word.
    static func backspace(_ count: Int) {
        guard count > 0 else { return }
        let key = CGKeyCode(kVK_Delete)
        for _ in 0..<count {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { continue }
                event.flags = []
                event.post(tap: .cghidEventTap)
            }
        }
    }
}

// MARK: - Permissions

enum Permissions {
    static var microphone: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }
    static var accessibility: Bool { AXIsProcessTrusted() }

    static func requestMicrophone(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
    }

    /// Shows the system Accessibility prompt (once per app identity).
    static func promptAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Hotkey (CGEventTap at the head of the session event stream)

final class HotkeyMonitor {
    var hotkey: Hotkey {
        didSet {
            guard hotkey != oldValue else { return }
            state = HotkeyState(hotkey: hotkey, mode: mode)
            // The event mask depends on the kind of hotkey: reinstall the tap (it syncs).
            if tap != nil { stop(); start() }
        }
    }
    var mode: TriggerMode {
        didSet {
            state = HotkeyState(hotkey: hotkey, mode: mode)
            if tap != nil { syncWithSystem() }
        }
    }
    var onPress: () -> Void = {}
    var onRelease: () -> Void = {}
    /// Key presses and mouse clicks that did not come from this process and are
    /// not the hotkey itself. A phrase correction is made only if this did not
    /// change since the phrase began typing (the caret cannot have moved and
    /// nothing else was typed). Main thread (the tap runs on the main run loop).
    private(set) var externalInputCount = 0

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// Whether the hotkey is down, from the key's real state (HotkeyState).
    private var state: HotkeyState

    init(hotkey: Hotkey, mode: TriggerMode) {
        self.hotkey = hotkey
        self.mode = mode
        state = HotkeyState(hotkey: hotkey, mode: mode)
    }

    var isRunning: Bool { tap != nil }

    /// Installs the tap on the main run loop. False when it cannot be created,
    /// which almost always means Accessibility is not granted yet.
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        // Key events for the hotkey and mouse-downs for `externalInputCount` (a
        // click can move the caret, which would make a phrase correction land in
        // the wrong place). flagsChanged and scrolling (the "was it a clean solo
        // tap?" bookkeeping) are tapped only for a modifier hotkey, so ordinary
        // scrolling never passes through here with an F-key hotkey.
        var types: [CGEventType] = [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        if hotkey.modifierKeycode != nil {
            types += [.flagsChanged, .scrollWheel]
        }
        var mask: CGEventMask = 0
        for t in types { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: hotkeyTapCallback, userInfo: refcon)
        else { return false }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        source = src
        syncWithSystem()  // a hotkey already held (the app launched with it down) is not a press
        return true
    }

    /// Reads whether the hotkey is down now and tells the state: when the tap is
    /// installed (held at launch: ignored until released) and re-enabled after
    /// macOS disabled it (a key-up lost meanwhile ends the hold).
    private func syncWithSystem() {
        let down: Bool
        if let mask = hotkey.modifierDeviceMask {
            // The same signal as the events: the modifier's device bit.
            down = CGEventSource.flagsState(.combinedSessionState).rawValue & mask != 0
        } else if let code = hotkey.functionKeycode {
            down = CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code))
        } else {
            preconditionFailure("a hotkey is either a modifier or an F-key")
        }
        let before = state
        output(state.sync(down: down))
        if state.heldAtStart != before.heldAtStart || state.isDown != before.isDown {
            log("hotkey sync: \(down ? "held down" : "up")\(state.heldAtStart ? ", ignored until released" : "")")
        }
    }

    private func output(_ out: HotkeyState.Output) {
        switch out {
        case .press: fire(onPress)
        case .release: fire(onRelease)
        case .none: break
        }
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Events went by unseen while the tap was off: count the gap as outside
            // input, so no correction or indicator removal trusts it.
            externalInputCount &+= 1
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            syncWithSystem()  // the hotkey's up or down may have gone by unseen
            return Unmanaged.passUnretained(event)
        }
        // Our own typed text (Typer posts from this process) is neither a hotkey
        // nor "other input": counting it would cancel a Right ⌥/⌘ tap made while
        // a delta is being typed, so the stop tap would be lost mid-dictation.
        if event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) {
            return Unmanaged.passUnretained(event)
        }
        let keycode = event.getIntegerValueField(.keyboardEventKeycode)

        if let fkey = hotkey.functionKeycode, (type == .keyDown || type == .keyUp), keycode == fkey {
            // ⌘/⌃/⌥ + F-key is someone else's shortcut: pass it through.
            // Once it is down (or held since the start), its release is ours whatever is held.
            if event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
                || state.isDown || state.heldAtStart {
                let now = ProcessInfo.processInfo.systemUptime
                if type == .keyUp {
                    output(state.key(down: false, at: now))
                } else if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    output(state.key(down: true, at: now))
                }
                return nil  // swallow: nothing reaches the focused app or Mission Control
            }
        }

        // Not ours and not the F-key hotkey (that returned above, auto-repeats
        // included): someone else's key press or click.
        switch type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown: externalInputCount &+= 1
        default: break
        }

        if hotkey.modifierKeycode != nil {
            switch type {
            case .flagsChanged:
                // Only the key's own event says whether it is down (HotkeyState.route).
                switch HotkeyState.route(flagsChangedKeycode: keycode, flags: event.flags.rawValue, hotkey: hotkey) {
                case .key(let down): output(state.key(down: down, at: ProcessInfo.processInfo.systemUptime))
                case .other: state.otherInput()
                case nil: break
                }
            case .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
                state.otherInput()
            default:
                break
            }
        }
        return Unmanaged.passUnretained(event)  // observe only
    }

    /// Runs a hotkey action after the tap callback returns. Starting capture
    /// (AVAudioEngine.start) can take hundreds of ms; doing it inside the
    /// callback stalls every keystroke in the session and risks
    /// tapDisabledByTimeout. The main queue keeps press/release in order.
    private func fire(_ action: @escaping () -> Void) {
        DispatchQueue.main.async(execute: action)
    }
}

private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                               refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
    return monitor.handle(type: type, event: event)
}

// MARK: - Microphone capture

/// AVAudioEngine input → 16 kHz mono Float32 on the tap thread. Hands samples to
/// `onSamples` (which must only enqueue: the C API is never called from here).
/// A device/format change (headset plugged, Bluetooth route) stops the engine;
/// the tap is then reinstalled with the new format and capture resumes.
final class AudioCapture {
    private let engine = AVAudioEngine()
    private var configObserver: NSObjectProtocol?
    private var onSamples: (([Float]) -> Void)?
    private var onFailure: ((Error) -> Void)?
    private var running = false

    func start(onSamples: @escaping ([Float]) -> Void, onFailure: @escaping (Error) -> Void) throws {
        stop()
        self.onSamples = onSamples
        self.onFailure = onFailure
        running = true
        do { try startEngine() } catch { stop(); throw error }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.restart() }
    }

    private func startEngine() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw ConfigError("no audio input device")
        }
        let resampler = try MonoResampler(from: format)
        let deliver = onSamples
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            do {
                let samples = try resampler.convert(buffer)
                if !samples.isEmpty { deliver?(samples) }
            } catch {
                log("capture conversion failed: \(error)")
            }
        }
        engine.prepare()
        try engine.start()
        log("capture: \(Int(format.sampleRate)) Hz × \(format.channelCount) → 16 kHz mono")
    }

    private func restart() {
        guard running else { return }
        log("capture: audio configuration changed, restarting input")
        do { try startEngine() } catch {
            stop()
            onFailure?(error)
        }
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        guard running || engine.isRunning else { return }  // never touch inputNode before first use
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}
