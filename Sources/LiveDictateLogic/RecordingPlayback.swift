import Foundation

/// My Recordings' Play/Stop: one recording plays at a time, and what else
/// happens stops it. Pure (the app's AVAudioPlayer does what `handle` says).
public struct RecordingPlayback: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        /// The Play/Stop button of a recording.
        case toggle(String)
        /// The player reached the end (or could not play).
        case finished(String)
        /// Another recording (or none) is selected.
        case selected(String?)
        case deleted(String)
        case deletedAll
        case windowClosed
        case retranscribing(String)
        /// The microphone is about to record: the speakers must be silent.
        case dictationStarted
    }

    public enum Action: Equatable, Sendable {
        case none
        /// Stop the player.
        case stop
        /// Stop whatever plays and play this recording.
        case play(String)
    }

    /// The recording playing now.
    public private(set) var playing: String?

    public init() {}

    public mutating func handle(_ event: Event) -> Action {
        switch event {
        case .toggle(let id):
            if playing == id { return stop() }
            playing = id
            return .play(id)
        case .finished(let id):
            if playing == id { playing = nil }
            return .none
        case .selected(let id):
            return playing != nil && playing != id ? stop() : .none
        case .deleted(let id):
            return playing == id ? stop() : .none
        case .deletedAll, .windowClosed, .retranscribing, .dictationStarted:
            return playing != nil ? stop() : .none
        }
    }

    private mutating func stop() -> Action {
        playing = nil
        return .stop
    }
}
