import AVFoundation
import AppKit
import LiveDictateCore
import SwiftUI

/// `live-dictate --screenshots <dir>` (hidden; scripts/screenshots.sh): renders
/// the app's real windows offscreen, in English and Russian, with invented
/// content (DemoContent), into `<dir>/<feature>-<lang>.png` at 2x.
///
/// Nothing is shown on screen (no window is ordered in; the app takes no Dock
/// icon or menu bar), no model is loaded, no permission asked. The settings live
/// in their own defaults domain, removed at the end, so the owner's settings and
/// hotwords never appear; the recordings are invented ones in a temporary folder.
///
/// The menu-bar menu cannot be drawn offscreen (macOS draws an NSMenu only while
/// it is open): its items come from the real SwiftUI menu (`NSHostingMenu`) and
/// are drawn here in the system menu's layout. The command-line picture is
/// illustrative too: real commands and the formats they print, invented content.
enum Screenshots {
    static let suite = "io.github.amx-community.live-dictate.screenshots"

    static func run(outDir: String) -> Int32 {
        let out = URL(fileURLWithPath: outDir, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("live-dictate: cannot create \(outDir): \(error)\n".utf8))
            return 1
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .aqua)

        UserDefaults.standard.removePersistentDomain(forName: suite)
        guard let defaults = UserDefaults(suiteName: suite) else { return 1 }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        // Set before AppSettings reads them: a later change would load a model, start a download...
        typealias K = AppSettings.Keys
        defaults.set(ModelCatalog.small.id, forKey: K.model)
        defaults.set(Hotkey.default.id, forKey: K.hotkey)
        defaults.set(TriggerMode.hold.rawValue, forKey: K.trigger)
        defaults.set(DictationBackend.cpu.rawValue, forKey: K.dictationBackend)
        defaults.set(false, forKey: K.streamingDictation)  // Recognition shows "No streaming" and its note
        defaults.set(true, forKey: K.speakers)
        defaults.set(true, forKey: K.keepRecordings)
        defaults.set(true, forKey: K.fixPhrases)
        defaults.set("", forKey: K.hotwords)
        defaults.set(SpeechVoice.male.rawValue, forKey: K.speechVoice)

        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-dictate-screenshots-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = RecordingStore(directory: temp.appendingPathComponent("recordings", isDirectory: true))
        let settings = AppSettings(defaults: defaults)
        let app = AppModel(settings: settings, store: store, readAloud: ReadAloudModel(cleanLeftovers: false))

        var written: [String] = []
        for lang in DemoContent.Language.allCases {
            settings.interfaceLanguage = lang == .en ? .en : .ru
            let shots = Shots(app: app, lang: lang, store: store)
            for (name, image) in shots.all() {
                let url = out.appendingPathComponent("\(name)-\(lang.rawValue).png")
                guard let data = image.representation(using: .png, properties: [:]) else { continue }
                do {
                    try data.write(to: url, options: .atomic)
                    written.append(url.lastPathComponent)
                } catch {
                    FileHandle.standardError.write(Data("live-dictate: cannot write \(url.path): \(error)\n".utf8))
                    return 1
                }
            }
        }
        print("wrote \(written.count) images into \(outDir): \(written.joined(separator: ", "))")
        return 0
    }

    /// Lets SwiftUI lay out and the store answer (it works on its own queue).
    static func settle(_ seconds: TimeInterval = 0.4) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// The window as it would look on screen (title bar, toolbar, content) at 2x.
    static func capture(_ window: NSWindow) -> NSBitmapImageRep {
        let view = window.contentView?.superview ?? window.contentView!  // the frame view: title bar included
        view.layoutSubtreeIfNeeded()
        return capture(view: view)
    }

    static func capture(view: NSView) -> NSBitmapImageRep {
        let bounds = view.bounds
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2),
                                   pixelsHigh: Int(bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    /// A window that is never ordered in, hosting `content`.
    static func window(_ content: NSViewController, title: String, resizable: Bool,
                       size: CGSize? = nil) -> NSWindow {
        let w = NSWindow(contentViewController: content)
        w.styleMask = resizable ? [.titled, .closable, .resizable, .miniaturizable] : [.titled, .closable]
        w.title = title
        w.appearance = NSAppearance(named: .aqua)
        if let size { w.setContentSize(size) }
        w.isReleasedWhenClosed = false
        return w
    }

    /// A SwiftUI view on its own (no window): the menu and the terminal pictures.
    static func render<V: View>(_ view: V) -> NSBitmapImageRep {
        let hosting = NSHostingView(rootView: view.environment(\.colorScheme, .light))
        hosting.appearance = NSAppearance(named: .aqua)
        hosting.frame = CGRect(origin: .zero, size: hosting.fittingSize)
        let w = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.contentView = hosting
        settle(0.2)
        hosting.layoutSubtreeIfNeeded()
        return capture(view: hosting)
    }
}

/// One language's pictures.
private struct Shots {
    let app: AppModel
    let lang: DemoContent.Language
    let store: RecordingStore
    var settings: AppSettings { app.settings }

    func all() -> [(String, NSBitmapImageRep)] {
        var shots: [(String, NSBitmapImageRep)] = []
        stageReady()
        shots.append(("menu-idle", menu()))
        stageReady(status: .recording)
        shots.append(("menu-recording", menu()))
        stageReady()
        for tab in SettingsTab.allCases {
            if tab == .models {
                stageReady(download: DownloadState(model: ModelCatalog.large, progress: 0.37))
            } else {
                stageReady()
            }
            shots.append(("settings-\(Self.fileName(tab))", settingsTab(tab)))
        }
        app.stageForScreenshot(status: .modelMissing(ModelCatalog.small), microphone: .authorized,
                               accessibility: false, installed: [], diarizationInstalled: false,
                               speechInstalled: false, download: DownloadState(model: ModelCatalog.small, progress: 0.64))
        shots.append(("permissions", permissions()))
        stageReady()
        shots.append(("transcribe-file", transcribeFile()))
        shots.append(("recordings", recordings()))
        shots.append(("read-aloud", readAloud()))
        shots.append(("cli", Screenshots.render(Terminal(lines: Self.cliLines(lang)))))
        return shots
    }

    static func fileName(_ tab: SettingsTab) -> String {
        switch tab {
        case .general: return "general"
        case .recognition: return "recognition"
        case .models: return "models"
        case .speakers: return "speakers"
        case .corrections: return "fixes"
        case .recordings: return "recordings"
        }
    }

    /// Ready to dictate, with every model but Multilingual-v2 on disk.
    private func stageReady(status: AppStatus = .ready, download: DownloadState? = nil) {
        app.stageForScreenshot(status: status, installed: [ModelCatalog.small.id], diarizationInstalled: true,
                               speechInstalled: true, download: download,
                               loadTimes: LoadTimes(load: 0.41, session: 0.38))
    }

    private func hosted<V: View>(_ view: V) -> NSHostingController<InterfaceLanguageRoot<V>> {
        NSHostingController(rootView: InterfaceLanguageRoot(settings: settings) { view })
    }

    // MARK: menu

    private func menu() -> NSBitmapImageRep {
        let windows = WindowManager(app: app)
        let content = InterfaceLanguageRoot(settings: settings) {
            MenuContent(app: app, settings: settings, windows: windows)
        }
        guard #available(macOS 14.4, *) else { return Screenshots.render(Text(verbatim: "macOS 14.4+")) }
        let menu = NSHostingMenu(rootView: content)
        Screenshots.settle(0.2)
        menu.update()
        let items = menu.items.map { item in
            MenuPicture.Item(title: item.title, enabled: item.isEnabled && item.action != nil,
                             separator: item.isSeparatorItem, shortcut: Self.shortcut(item))
        }
        let icon = app.status == .recording
            ? MenuBarIcon.recording(description: L10n.tr("status.recording"))
            : NSImage(systemSymbolName: app.status.symbol, accessibilityDescription: nil) ?? NSImage()
        return Screenshots.render(MenuPicture(items: items, icon: icon, template: app.status != .recording))
    }

    private static func shortcut(_ item: NSMenuItem) -> String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        var s = ""
        let m = item.keyEquivalentModifierMask
        if m.contains(.control) { s += "⌃" }
        if m.contains(.option) { s += "⌥" }
        if m.contains(.shift) { s += "⇧" }
        if m.contains(.command) { s += "⌘" }
        return s + item.keyEquivalent.uppercased()
    }

    // MARK: windows

    private func settingsTab(_ tab: SettingsTab) -> NSBitmapImageRep {
        settings.settingsTab = tab
        let controller = SettingsTabController(context: SettingsContext(
            app: app, settings: settings, vadAvailable: true, openModels: {}, openRecordings: {}))
        controller.transitionOptions = []
        let w = Screenshots.window(controller, title: tab.label, resizable: false)
        w.toolbarStyle = .preference
        controller.select(tab)
        Screenshots.settle()
        if let size = controller.tabViewItems.first(where: { ($0.identifier as? String) == tab.rawValue })?
            .viewController?.view.fittingSize {
            w.setContentSize(size)
        }
        w.title = tab.label
        Screenshots.settle()
        return Screenshots.capture(w)
    }

    private func permissions() -> NSBitmapImageRep {
        let w = Screenshots.window(hosted(OnboardingView(app: app, settings: settings, openModels: {}, close: {})),
                                   title: L10n.tr("window.welcome"), resizable: false)
        Screenshots.settle()
        return Screenshots.capture(w)
    }

    private func transcribeFile() -> NSBitmapImageRep {
        let demo = DemoContent.fileTranscription(lang)
        let result = DictationController.FileTranscription(transcript: demo.transcript, diarization: demo.diarization,
                                                           speakers: demo.speakers, speakersError: nil)
        let view = DropZoneView(app: app, settings: settings, initial: .done(demo.name, result))
        let w = Screenshots.window(hosted(view), title: L10n.tr("window.dropZone"), resizable: true,
                                   size: CGSize(width: 760, height: 440))
        Screenshots.settle()
        return Screenshots.capture(w)
    }

    private func recordings() -> NSBitmapImageRep {
        store.deleteAllNow()
        for (record, samples) in DemoContent.recordings(lang, now: Self.now) {
            try? store.saveNow(record, samples: samples)
        }
        let library = app.library
        library.windowOpened()
        for _ in 0..<40 where library.records.isEmpty { Screenshots.settle(0.05) }
        library.selection = library.records.first?.id
        let hosting = hosted(RecordingsView(settings: settings, library: library, openModels: {}, openSettings: {}))
        hosting.sizingOptions = [.minSize]
        let w = Screenshots.window(hosting, title: L10n.tr("window.recordings"), resizable: true,
                                   size: CGSize(width: 1000, height: 480))
        Screenshots.settle(0.6)
        let image = Screenshots.capture(w)
        library.windowClosed()
        return image
    }

    private func readAloud() -> NSBitmapImageRep {
        let doc = DemoContent.markdownDocument(lang)
        let pieces = SentenceSplitter.split(MarkdownSpeech.speakableText(doc.text)).map(\.text)
        app.readAloud.stageForScreenshot(text: doc.text, documentName: doc.name, markdown: true, pieces: pieces,
                                         synthesized: min(6, pieces.count), played: 2, wall: 2.3, speech: 21.4)
        let w = Screenshots.window(hosted(ReadAloudView(app: app, settings: settings, model: app.readAloud)),
                                   title: L10n.tr("window.readAloud"), resizable: true,
                                   size: CGSize(width: 840, height: 600))
        Screenshots.settle()
        return Screenshots.capture(w)
    }

    /// A fixed moment, so the dates in the pictures do not change from run to run.
    static let now: Date = {
        var c = DateComponents()
        (c.year, c.month, c.day, c.hour, c.minute) = (2026, 12, 3, 10, 42)
        return Calendar.current.date(from: c) ?? Date()
    }()

    // MARK: command line

    static func cliLines(_ lang: DemoContent.Language) -> [Terminal.Line] {
        // `say` speaks Russian: its progress shows the Russian note in both pictures.
        let book = DemoContent.markdownDocument(.ru).text
        let sentences = SentenceSplitter.split(MarkdownSpeech.speakableText(book)).map(\.text)
        let n = sentences.count
        var lines: [Terminal.Line] = [.command("live-dictate say -v male --progress -o out.m4a -f book.md"),
                                      .output("model 0.68 s, session 0.71 s (metal); \(n) sentences, male")]
        for (i, s) in sentences.prefix(3).enumerated() {
            let speech = 1.6 + Double(s.count) * 0.055
            lines.append(.output(String(format: "%d/%d  %.1f s in %.2f s  %@", i + 1, n, speech, speech * 0.11,
                                        s.count > 48 ? String(s.prefix(47)) + "…" : s)))
        }
        lines.append(.output("…"))
        lines.append(.output("wrote /Users/demo/out.m4a (m4a): 38.6 s of audio in 4.3 s (RTF 0.111)"))
        lines.append(.blank)
        lines.append(.command("echo Привет | live-dictate say"))
        lines.append(.blank)
        let demo = DemoContent.fileTranscription(lang)
        lines.append(.command("live-dictate asr \(lang == .en ? "meeting.m4a" : "встреча.m4a") --speakers"))
        for line in demo.transcript.displayText(speakers: demo.speakers, words: false).split(separator: "\n") {
            lines.append(.output(String(line)))
        }
        return lines
    }
}

// MARK: - Pictures drawn here

/// The menu-bar item and its open menu, in the system menu's layout (the items
/// are the real menu's, see Screenshots).
private struct MenuPicture: View {
    struct Item: Hashable {
        var title: String
        var enabled: Bool
        var separator: Bool
        var shortcut: String
    }

    let items: [Item]
    let icon: NSImage
    let template: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack {
                Spacer()
                iconView
                    .frame(width: 16, height: 16)
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.1)))
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Color(white: 0.93))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    if item.separator {
                        Rectangle().fill(Color.black.opacity(0.1)).frame(height: 1)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                    } else {
                        HStack(spacing: 24) {
                            Text(item.title).lineLimit(1)
                            Spacer(minLength: 0)
                            if !item.shortcut.isEmpty {
                                Text(item.shortcut).foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(item.enabled ? Color.primary : Color.secondary)
                        .padding(.horizontal, 14)
                        .frame(height: 22)
                    }
                }
            }
            .font(.system(size: 13))
            .padding(.vertical, 5)
            .frame(minWidth: 260)
            .fixedSize()
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.97)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.black.opacity(0.12)))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            .padding([.horizontal, .bottom], 18)
        }
        .background(Color.white)
    }

    @ViewBuilder
    private var iconView: some View {
        if template {
            Image(nsImage: icon).renderingMode(.template).foregroundStyle(.primary)
        } else {
            Image(nsImage: icon)
        }
    }
}

/// A terminal window: dark, monospaced, a prompt per command.
struct Terminal: View {
    enum Line: Hashable {
        case command(String)
        case output(String)
        case blank
    }

    let lines: [Line]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ForEach([Color.red, .yellow, .green], id: \.self) { c in
                    Circle().fill(c.opacity(0.85)).frame(width: 12, height: 12)
                }
                Spacer()
            }
            .padding(12)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    switch line {
                    case .command(let c):
                        (Text("$ ").foregroundColor(Color(red: 0.45, green: 0.85, blue: 0.45))
                            + Text(c).foregroundColor(.white))
                    case .output(let o):
                        Text(o).foregroundColor(Color(white: 0.78))
                    case .blank:
                        Text(" ")
                    }
                }
            }
            .font(.system(size: 12.5, design: .monospaced))
            .textSelection(.disabled)
            .fixedSize()
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .frame(width: 900, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(red: 0.12, green: 0.12, blue: 0.14)))
        .padding(1)
    }
}
