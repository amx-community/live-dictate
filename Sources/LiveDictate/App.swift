import AppKit
import Combine
import LiveDictateCore
import SwiftUI

/// Entry point. `live-dictate say|tts|asr …` (HeadlessCommand) runs a command
/// and exits before anything of the app is set up: no NSApplication, so no
/// menu-bar item, window, Dock icon, hotkey tap or permission prompt, and a
/// running copy of the app keeps its hotkey and menu. Any other argument
/// (`--help`, a typo) prints the usage and exits — only no arguments, or what
/// macOS adds itself, start the app (LaunchArguments) — and a second copy of the
/// app exits at once. `--l10n-check` (hidden, for verifying a build) prints the
/// localization the bundle resolves and exits the same way.
@main
enum Entry {
    static func main() {
        switch LaunchArguments.classify(Array(CommandLine.arguments.dropFirst())) {
        case .command(let name, let args):
            // The settings Transcribe a File uses, read straight from the app's defaults
            // (nothing else of AppSettings: it would also touch the interface language).
            let d = UserDefaults.standard
            typealias K = AppSettings.Keys
            let defaults = HeadlessCommand.AppDefaults(
                modelID: d.string(forKey: K.model), head: d.string(forKey: K.head) == "raw" ? "raw" : "e2e",
                hotwords: d.string(forKey: K.hotwords) ?? "", languageHint: d.string(forKey: K.languageHint) ?? "")
            // Through exitSafely: a command's sessions are freed when it returns; if one
            // were not, a plain exit() would abort in ggml's Metal teardown.
            AudioCppLibrary.exitSafely(HeadlessCommand.run([name] + args, defaults: defaults) ?? 2)
        case .help:
            print(LaunchArguments.usage)
            exit(0)
        case .invalid(let arg):
            FileHandle.standardError.write(Data("live-dictate: unknown command or option \(arg)\n\(LaunchArguments.usage)\n".utf8))
            exit(2)
        case .screenshots(let dir):
            // The README pictures (scripts/screenshots.sh): offscreen, nothing shown, then exit.
            exit(Screenshots.run(outDir: dir))
        case .app:
            break
        }
        if CommandLine.arguments.contains("--l10n-check") {
            L10n.printCheck()
            return
        }
        // One app at a time: a second copy would add a second menu-bar item and hotkey tap.
        guard SingleInstance.mayLaunch() else { exit(0) }
        LiveDictateApp.main()
    }
}

/// One copy of the app at a time. The same copy started again: the running one
/// is brought forward and this one exits. Another copy (say a fresh build while
/// the installed one runs): an alert offers to quit that one and go on. Then a
/// lock on `app.lock` in Application Support, held for the app's lifetime,
/// closes the race of two copies started at once.
enum SingleInstance {
    /// The lock file's descriptor, open (and locked) until the process exits.
    nonisolated(unsafe) private static var lockFD: Int32 = -1

    static func mayLaunch() -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return true }  // a bare binary (swift run)
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != me }
        if let other = others.first {
            if same(other.bundleURL, Bundle.main.bundleURL) {
                stderr("Live Dictate is already running: brought forward")
                other.activate()
                return false
            }
            guard askToQuit(others) else { return false }
        }
        return takeLock()
    }

    private static func same(_ a: URL?, _ b: URL) -> Bool {
        a?.resolvingSymlinksInPath().standardizedFileURL == b.resolvingSymlinksInPath().standardizedFileURL
    }

    /// "Another copy is running (path). Quit it and start this one?"; true once it has quit.
    private static func askToQuit(_ others: [NSRunningApplication]) -> Bool {
        let path = others.first?.bundleURL?.path ?? "?"
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.tr("launch.other.title")
        alert.informativeText = L10n.tr("launch.other.message", path)
        alert.addButton(withTitle: L10n.tr("launch.other.quit"))
        alert.addButton(withTitle: L10n.tr("launch.other.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        for other in others { other.terminate() }
        let deadline = Date().addingTimeInterval(5)
        while others.contains(where: { !$0.isTerminated }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))  // isTerminated is updated on the run loop
        }
        if others.contains(where: { !$0.isTerminated }) {
            let stuck = NSAlert()
            stuck.messageText = L10n.tr("launch.other.stuck.title")
            stuck.informativeText = L10n.tr("launch.other.stuck.message", path)
            stuck.runModal()
            return false
        }
        return true
    }

    private static func takeLock() -> Bool {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("live-dictate", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent("app.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return true }  // no lock to take: the running-app check above stands
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            stderr("Live Dictate is already starting")
            return false
        }
        lockFD = fd
        return true
    }

    private static func stderr(_ message: String) {
        FileHandle.standardError.write(Data("live-dictate: \(message)\n".utf8))
    }
}

struct LiveDictateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            InterfaceLanguageRoot(settings: delegate.app.settings) {
                MenuContent(app: delegate.app, settings: delegate.app.settings, windows: delegate.windows)
            }
        } label: {
            MenuLabel(app: delegate.app, settings: delegate.app.settings)
        }
        .menuBarExtraStyle(.menu)
    }
}

struct MenuLabel: View {
    @ObservedObject var app: AppModel
    /// Observed for the language of the recording icon's accessibility description.
    @ObservedObject var settings: AppSettings
    var body: some View {
        if app.status == .recording {
            Image(nsImage: MenuBarIcon.recording(description: L10n.tr("status.recording")))
        } else if let d = app.download {
            Text(String(format: "↓%.0f%%", d.progress * 100))
        } else {
            Image(systemName: app.status.symbol)
        }
    }
}

/// The menu-bar icon while the microphone records: a white microphone on a red
/// disc, unmistakable on a light or a dark menu bar. MenuBarExtra shows an
/// `Image(systemName:)` label as a template (one colour; `.foregroundStyle` is
/// ignored), so the colours are drawn into an NSImage marked non-template, which
/// the status item shows as is. The other states stay template SF Symbols that
/// follow the menu bar's appearance.
enum MenuBarIcon {
    /// The image, its accessibility description set to `description` (the UI language may change).
    static func recording(description: String) -> NSImage {
        recordingImage.accessibilityDescription = description
        return recordingImage
    }

    private static let recordingImage: NSImage = {
        let symbol = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: rect).fill()
            guard let symbol else { return true }
            // Tint the (black) symbol white in its own image, then centre it on the disc.
            let s = symbol.size
            let white = NSImage(size: s, flipped: false) { r in
                symbol.draw(in: r)
                NSColor.white.set()
                r.fill(using: .sourceAtop)
                return true
            }
            white.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2,
                                  width: s.width, height: s.height))
            return true
        }
        image.isTemplate = false
        return image
    }()
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let app = AppModel()
    lazy var windows = WindowManager(app: app)

    func applicationDidFinishLaunching(_ notification: Notification) {
        if (AudioCppLibrary.abiVersion >> 16) != AudioCppLibrary.expectedMajor {
            log("audio.cpp ABI mismatch")
        }
        AudioCppLibrary.setLogHandler({ line in log("audio.cpp: \(line.trimmingCharacters(in: .newlines))") },
                                      minimumLevel: 3)
        app.launch()
        if app.needsOnboarding { windows.show(.onboarding) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Every model and session released (or _exit): ggml's Metal teardown aborts otherwise.
        app.prepareToQuit()
    }
}

/// Plain NSWindows hosting SwiftUI views: an LSUIElement app has no Dock icon
/// or main menu, and these come to the front reliably from a menu-bar click.
/// Settings is the exception in its content: a toolbar-tab controller whose
/// panes are SwiftUI (`SettingsTabController`).
final class WindowManager: NSObject, NSWindowDelegate {
    enum Kind { case onboarding, settings, dropZone, recordings, readAloud }
    private let app: AppModel
    private var open: [Kind: NSWindow] = [:]
    /// The open Settings window's tabs (its title is the selected pane's).
    private var settingsTabs: SettingsTabController? {
        open[.settings]?.contentViewController as? SettingsTabController
    }
    private var languageChange: AnyCancellable?

    init(app: AppModel) {
        self.app = app
        super.init()
        // The contents re-render by themselves; the titles were set once. @Published
        // emits before the value is stored (and L10n switched): retitle on the next turn.
        languageChange = app.settings.$interfaceLanguage.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.retitle() }
    }

    private func title(_ kind: Kind) -> String {
        switch kind {
        case .onboarding: return L10n.tr("window.welcome")
        case .settings: return (settingsTabs?.selectedTab ?? app.settings.settingsTab).label
        case .dropZone: return L10n.tr("window.dropZone")
        case .recordings: return L10n.tr("window.recordings")
        case .readAloud: return L10n.tr("window.readAloud")
        }
    }

    private func retitle() {
        settingsTabs?.relabel()
        for (kind, window) in open { window.title = title(kind) }
    }

    /// Opens Settings on the given pane.
    func showSettings(_ tab: SettingsTab) {
        if open[.settings] == nil { app.settings.settingsTab = tab }  // opens on it, sized and centred for it
        show(.settings)
        settingsTabs?.select(tab)
    }

    func show(_ kind: Kind) {
        if let w = open[kind] {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            return
        }
        let content: NSViewController
        switch kind {
        case .onboarding:
            content = hosted(OnboardingView(app: app, settings: app.settings,
                                            openModels: { [weak self] in self?.showSettings(.models) },
                                            close: { [weak self] in self?.close(.onboarding) }))
        case .settings:
            content = SettingsTabController(context: SettingsContext(
                app: app, settings: app.settings, vadAvailable: app.vadPath != nil,
                openModels: { [weak self] in self?.showSettings(.models) },
                openRecordings: { [weak self] in self?.show(.recordings) }))
        case .dropZone:
            content = hosted(DropZoneView(app: app, settings: app.settings))
        case .readAloud:
            content = hosted(ReadAloudView(app: app, settings: app.settings, model: app.readAloud))
        case .recordings:
            app.library.windowOpened()
            let hosting = hosted(RecordingsView(settings: app.settings, library: app.library,
                                                openModels: { [weak self] in self?.showSettings(.models) },
                                                openSettings: { [weak self] in self?.showSettings(.recordings) }))
            // The recordings window is sized by the user (and remembered); SwiftUI only sets its minimum.
            hosting.sizingOptions = [.minSize]
            content = hosting
        }
        let w = NSWindow(contentViewController: content)
        w.title = title(kind)
        w.styleMask = [.dropZone, .recordings, .readAloud].contains(kind)
            ? [.titled, .closable, .resizable, .miniaturizable] : [.titled, .closable]
        if kind == .settings { w.toolbarStyle = .preference }  // centred tabs, as in the system's Settings windows
        w.isReleasedWhenClosed = false
        w.delegate = self
        if kind == .recordings {
            w.setContentSize(RecordingsView.defaultSize)
            w.center()
            w.setFrameUsingName(Self.recordingsFrameName)  // the last frame, when there is one
            w.setFrameAutosaveName(Self.recordingsFrameName)
        } else {
            w.center()
        }
        open[kind] = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    private func hosted<V: View>(_ view: V) -> NSHostingController<InterfaceLanguageRoot<V>> {
        NSHostingController(rootView: InterfaceLanguageRoot(settings: app.settings) { view })
    }

    func close(_ kind: Kind) { open[kind]?.close() }

    /// UserDefaults key of the recordings window's frame (`NSWindow Frame <name>`).
    static let recordingsFrameName = "RecordingsWindow"

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        if open[.readAloud] === w {
            app.readAloud.windowClosed()  // stops reading and frees the model; the text stays
        }
        if open[.recordings] === w {
            app.library.windowClosed()
            // Saved now and released, so the next window can claim the name even if this one lingers.
            w.saveFrame(usingName: Self.recordingsFrameName)
            w.setFrameAutosaveName("")
        }
        open = open.filter { $0.value !== w }
    }
}
