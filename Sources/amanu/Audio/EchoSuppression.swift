import Foundation

/// How much echo offline cancellation took out of the microphone, judged from
/// the audio it ran on.
///
/// LocalVQE fails silently: a delay it cannot follow leaves the echo in, and
/// the cleaned track looks no different from a good one in meta.json or the
/// log. The measure compares the microphone before and after cancellation on
/// the 16 ms hops where the far end is playing and the microphone is in the
/// quieter half of such hops in that minute — the far end talking and the
/// person at the Mac silent, so what the microphone holds is mostly echo.
/// It is an approximation, with no clean recording of the near voice to
/// compare with, but on the 54 speaker calls it was tuned on it separates
/// a failed run (−1…−3 dB) from a working one (−6…−17 dB).
///
/// About 0 dB means nothing on a call with no echo to remove (headphones, a
/// far end too quiet to reach the microphone), so the measure also says
/// whether there was echo: how far the microphone on such hops sits above its
/// own floor while the far end is silent in the same half minute.
struct EchoSuppression: Sendable, Equatable {
    /// The median minute of `minutesDB`, or nil when the far end never played
    /// long enough to judge.
    let wholeCallDB: Double?
    /// Cancelled over original energy on the echo hops, minute by minute, in
    /// dB; nil for a minute without enough playback.
    let minutesDB: [Double?]
    /// Mean microphone energy on echo hops over the microphone's floor while
    /// the far end is silent, both in the same half minute, in dB, for the
    /// median half minute; nil when no half minute has enough of both.
    let echoOverFloorDB: Double?

    /// Below this the microphone holds nothing the far end put there. Calls
    /// with echo measured +14…+37 dB, calls without −3…+2 dB, and synthetic
    /// headphones calls with a vacuum on all or the last 40% of them +0…+1.
    static let echoThresholdDB = 10.0
    /// Above this the cancellation did not work. Working calls measured
    /// −5.6…−17 dB in their median minute, runs that lost the echo for the
    /// whole call −1.2 and −3.2 dB. A call whose delay drifted to 800 ms and
    /// lost half its minutes sat right on the line (−5.0).
    static let failureThresholdDB = -5.0
    /// A minute whose suppression is above this counts as weak in the log.
    static let weakMinuteDB = -3.0

    var echoHeard: Bool { (echoOverFloorDB ?? -.infinity) >= Self.echoThresholdDB }
    /// Echo was there and the cancellation left it in.
    var failed: Bool { echoHeard && (wholeCallDB ?? -.infinity) > Self.failureThresholdDB }
    var weakMinutes: Int { minutesDB.compactMap { $0 }.filter { $0 > Self.weakMinuteDB }.count }

    /// Mean square of a hop.
    static func energy(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)
    }

    /// −50 dBFS RMS: the far end is playing.
    static let playing: Float = 0.003 * 0.003
    /// −70 dBFS RMS: the far end is silent.
    static let silent: Float = 0.0003 * 0.0003
    static let hopsPerMinute = 60 * EchoCanceller.sampleRate / EchoCanceller.frameSize
    static let hopsPerBlock = hopsPerMinute / 2

    /// Per-hop mean squares of the microphone before and after cancellation
    /// and of the reference, all on the same hops.
    init(microphone: [Float], cleaned: [Float], reference: [Float]) {
        let count = min(microphone.count, cleaned.count, reference.count)
        var minutes: [Double?] = []
        for start in stride(from: 0, to: count, by: Self.hopsPerMinute) {
            let hops = (start..<min(count, start + Self.hopsPerMinute)).filter { reference[$0] > Self.playing }
            guard hops.count >= 200 else { minutes.append(nil); continue }
            let median = hops.map { microphone[$0] }.sorted()[hops.count / 2]
            let quiet = hops.filter { microphone[$0] <= median }
            let b = quiet.reduce(0.0) { $0 + Double(microphone[$1]) }
            let a = quiet.reduce(0.0) { $0 + Double(cleaned[$1]) }
            minutes.append(b > 0 ? Self.decibels(a, b) : nil)
        }
        // Every minute counts once. Summing energy across minutes would let
        // one minute of someone talking over the far end, whose quiet half
        // is speech the canceller rightly keeps, outweigh an hour of echo.
        minutesDB = minutes
        wholeCallDB = Self.median(minutes.compactMap { $0 })
        // Echo follows the far end and noise does not, so the microphone is
        // compared with its own floor in the same half minute: a vacuum or a
        // fan that starts mid-call raises both, where a floor taken over the
        // whole call came from the quiet part and made the noise sound like
        // echo. Half a minute keeps a noise that starts inside one block from
        // spoiling more than that block, and still holds enough silence from
        // the far end on a busy call.
        // ponytail: noise that comes and goes within half a minute (dishes,
        // a blender) can still beat the floor and read as echo, as it did
        // before; telling it apart needs the microphone to follow the
        // reference hop by hop, which the per-hop energies alone cannot show.
        var blocks: [Double] = []
        for start in stride(from: 0, to: count, by: Self.hopsPerBlock) {
            let range = start..<min(count, start + Self.hopsPerBlock)
            let echoHops = range.filter { reference[$0] > Self.playing }.map { microphone[$0] }
            // Exact zeros are a gated or padded microphone, not a room floor.
            let floor = range.filter { reference[$0] < Self.silent && microphone[$0] > 0 }
                .map { microphone[$0] }.sorted()
            guard echoHops.count >= 100, floor.count >= 50 else { continue }
            let median = echoHops.sorted()[echoHops.count / 2]
            let quiet = echoHops.filter { $0 <= median }
            let echo = quiet.reduce(0.0) { $0 + Double($1) } / Double(quiet.count)
            // The tenth percentile, where the whole call could afford the
            // fifth part: half a minute has fewer pauses free of the person at
            // the Mac and of echo still ringing after the far end stops, and
            // at the fifth part the quietest speaker call fell to +8 dB.
            blocks.append(Self.decibels(echo, Double(floor[floor.count / 10])))
        }
        echoOverFloorDB = Self.median(blocks)
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted(), middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    private static func decibels(_ numerator: Double, _ denominator: Double) -> Double {
        10 * log10((numerator + 1e-20) / (denominator + 1e-20))
    }

    /// What meta.json keeps.
    var metadata: [String: Any] {
        func rounded(_ value: Double?) -> Any { value.map { ($0 * 10).rounded() / 10 + 0 } ?? NSNull() }
        return [
            "suppression_db": rounded(wholeCallDB),
            "suppression_db_by_minute": minutesDB.map(rounded),
            "echo_over_floor_db": rounded(echoOverFloorDB),
            "echo_heard": echoHeard,
            "weak_minutes": weakMinutes,
        ]
    }
}
