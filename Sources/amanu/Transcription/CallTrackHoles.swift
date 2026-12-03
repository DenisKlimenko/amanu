import Foundation

/// Stretches where the far end was talking and the transcript has almost
/// nothing of it.
///
/// Gemini drops a minute of the far end now and then and keeps the fillers
/// around it, so no stretch goes wordless long enough for the engine's own
/// gap check: on 2026.12.02 a Polish monologue inside a piece that had started
/// in Russian came back as seven "Угу"; on 2026.11.27 the recruiter's switch
/// from English to Polish lost a minute the same way; on 2026.11.17 the first
/// forty seconds of a piece went. The call track knows where the far end
/// spoke, so a window in which it is loud most of the time while the words
/// of every speaker add up to less than one for every two loud seconds is
/// one the transcript skipped. Ordinary speech carries one to two and a half
/// words a second, and the stretches lost carried 0.15 to 0.6.
///
/// It looks twice. Forty-five seconds finds the minutes; a second look at
/// twenty, away from what the first found, finds the single turns lost the
/// same way — across the archive, as many words again as the long holes held.
/// Twenty alone would not do: it narrows the long holes by five to fifteen
/// seconds, and on 2026.12.02 where the excerpt started changed what came back.
enum CallTrackHoles {
    static let window = 45
    /// Loud seconds a window needs: a call track mostly quiet is a pause or
    /// a hold, not speech lost.
    static let loudEnough = 30
    static let shortWindow = 20
    static let shortLoudEnough = 13
    static let step = 5
    static let wordsPerLoudSecond = 0.5

    /// `loud[i]` is whether second `i` of the call track is at speech level;
    /// the call track starts `offset` seconds into the session. Returned on
    /// the session clock, in order, overlapping windows merged.
    static func find(
        in segments: [Transcript.Segment], loud: [Bool], offset: TimeInterval
    ) -> [Range<TimeInterval>] {
        let count = loud.count
        // Each segment's words spread evenly over its span: Gemini's segments
        // are rebuilt from timed words, so a segment's span is where its
        // words are.
        var words = [Double](repeating: 0, count: count)
        for segment in segments {
            let start = Double(segment.start_ms) / 1000 - offset
            let end = max(Double(segment.end_ms) / 1000 - offset, start + 0.5)
            let perSecond = Double(segment.text.split(separator: " ").count) / (end - start)
            // Clamped both ways: the microphone can run on past the call
            // track, or start before it.
            let first = max(0, Int(start)), last = min(count, Int(end) + 1)
            guard first < last else { continue }
            for second in first..<last {
                let overlap = min(Double(second + 1), end) - max(Double(second), start)
                if overlap > 0 { words[second] += perSecond * overlap }
            }
        }
        let long = scan(words, loud, window: window, loudEnough: loudEnough)
        let short = scan(words, loud, window: shortWindow, loudEnough: shortLoudEnough)
            .filter { turn in !long.contains { $0.overlaps(turn) } }
        return (long + short).sorted { $0.lowerBound < $1.lowerBound }
            .map { Double($0.lowerBound) + offset..<Double($0.upperBound) + offset }
    }

    private static func scan(
        _ words: [Double], _ loud: [Bool], window: Int, loudEnough: Int
    ) -> [Range<Int>] {
        guard loud.count >= window else { return [] }
        var holes: [Range<Int>] = []
        for start in stride(from: 0, through: loud.count - window, by: step) {
            let end = start + window
            let heard = loud[start..<end].count { $0 }
            guard heard >= loudEnough,
                  words[start..<end].reduce(0, +) < wordsPerLoudSecond * Double(heard)
            else { continue }
            if let last = holes.last, start <= last.upperBound {
                holes[holes.count - 1] = last.lowerBound..<end
            } else {
                holes.append(start..<end)
            }
        }
        return holes
    }
}
