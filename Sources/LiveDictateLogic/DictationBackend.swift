import Foundation

/// Where live dictation runs (Settings › Recognition › "Dictation runs on"):
/// the streaming session with its endpoint VAD. Default CPU for everyone,
/// existing users included (the setting is new): measured on an M1 without Low
/// Power Mode, GigaAM-v4 streaming on the CPU has RTF 0.062 against 0.113 on
/// Metal, text lags 21 ms against 30 ms (p50), uses about the same power, and
/// has no first-launch shader compile. Batch work (Transcribe a File, `asr`,
/// speakers, Read Aloud) stays on Metal, where it takes 4–13× less energy.
public enum DictationBackend: String, CaseIterable, Sendable {
    case cpu
    case metal

    public static let `default` = DictationBackend.cpu

    /// The stored value, or the default for none or an unknown one.
    public init(stored: String?) {
        self = stored.flatMap(Self.init(rawValue:)) ?? .default
    }

    /// The audio.cpp backend name (`Backend.name`).
    public var backendName: String { rawValue }
}

/// Backends of the short offline runs around dictation, chosen by measurement
/// (M1, AC power, warm sessions, 4 CPU threads; probe `phrase-bench`, README):
/// - a phrase fix (a 1–10 s phrase, no VAD) is faster on Metal — 942 ms against
///   1152 ms for eight clips of 1–10 s — and keeps the CPU free for the stream
///   that goes on meanwhile: it stays on Metal whatever the dictation setting;
/// - an offline pass with Silero VAD chunking is faster on the CPU (1259 against
///   1726 ms on the same clips; 6.1 s against 10.3 s for 180 s), where Silero is
///   cheap: that pass follows the dictation setting.
public enum DictationOfflineBackend {
    public static let phraseFix = DictationBackend.metal.backendName
}
