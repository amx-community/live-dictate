import Foundation

extension FinishTail.SpeechTracker {
    /// Takes one push's VAD events, in order: a speech start, or an endpoint
    /// (SPEECH_SEGMENT / SPEECH_END, as `StreamUpdate.segmentEnded` counts them).
    public mutating func absorb(_ update: StreamUpdate) {
        for v in update.voiceActivity { record(v.kind == .speechStart ? .speechStart : .endpoint) }
    }
}

extension FinishTail {
    /// The finish of a stream: what `plan` would type from `final`, and whether
    /// to type it. `dropped` is set when it is not to be typed.
    public static func check(final: StreamFinal, plan: TypingPlan,
                             tracker: SpeechTracker) -> (decision: Decision, dropped: DroppedTail?) {
        guard let tail = plan.tail(final: final.text) else { return (.keep, nil) }  // a divergence: TypingPlan reports it
        let confidences = confidences(ofTail: tail, final: final.words.map(\.confidence))
        let decision = decide(tail: tail, streamed: plan.streamText, tracker: tracker, confidences: confidences)
        guard case .drop(let reason) = decision else { return (decision, nil) }
        return (decision, DroppedTail(text: tail, confidence: confidences.max(), reason: reason))
    }
}
