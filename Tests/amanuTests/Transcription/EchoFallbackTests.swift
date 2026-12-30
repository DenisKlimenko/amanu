import Foundation
import Testing

@testable import amanu

/// Offline echo cancellation failing is a worse transcript, not no transcript.
@Suite(.freshHome)
struct EchoFallbackTests {
    /// Fails partway through the meeting, the way a NaN from the native
    /// library does: after the canceller has already produced some audio.
    private final class BreaksPartway: EchoCancellationBackend {
        let sampleRate = 16_000
        let hopSize = 256
        private var hops = 0

        func process(microphone: [Float], reference: [Float]) throws -> [Float] {
            hops += 1
            if hops > 20 { throw EchoCancellationError.invalidOutput }
            return microphone
        }
    }

    /// Passes the microphone through scaled by `gain`, one hop late like
    /// LocalVQE: 1 leaves the echo in, 0.1 takes 20 dB out.
    private final class Scales: EchoCancellationBackend {
        let sampleRate = 16_000
        let hopSize = 256
        let gain: Float
        private var pending = [Float](repeating: 0, count: 256)
        init(_ gain: Float) { self.gain = gain }

        func process(microphone: [Float], reference: [Float]) throws -> [Float] {
            defer { pending = microphone.map { $0 * gain } }
            return pending
        }
    }

    /// A minute of call: the far end talks two seconds in four, the person at
    /// the Mac talks in every other gap, over a faint room floor. With `echo` the far
    /// end also reaches the microphone `delay` samples later (50 ms unless
    /// said) at a third of its level. `talk` and `pause` set the far end's
    /// turns in seconds.
    private static func call(
        echo: Bool, delay: Int = 800, talk: Int = 2, pause: Int = 2
    ) -> (mic: [Float], system: [Float]) {
        var seed: UInt32 = 1
        func noise() -> Float {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Float(seed) / Float(UInt32.max) * 2 - 1
        }
        let count = 60 * 16_000, cycle = (talk + pause) * 16_000
        var system = [Float](repeating: 0, count: count), mic = system
        for i in 0..<count {
            let farTalks = i % cycle < talk * 16_000
            system[i] = farTalks ? 0.1 * noise() : 0
            let nearTalks = !farTalks && i / cycle % 2 == 0
            mic[i] = 0.0005 * noise() + (nearTalks ? 0.05 * noise() : 0)
            if echo, i >= delay { mic[i] += system[i - delay] / 3 }
        }
        return (mic, system)
    }

    private static func transcribe(
        tracks: (mic: [Float], system: [Float])? = nil,
        with factory: @escaping TranscriptionCoordinator.EchoCancellerFactory
    ) async throws -> (URL, FakeEngine) {
        let recordings = try TestRecordings()
        let dir = try recordings.session("2026-09-28-a")
        if let tracks {
            try TestAudio.write(to: dir.appendingPathComponent("mic.caf"), sampleRate: 16_000, samples: [tracks.mic])
            try TestAudio.write(
                to: dir.appendingPathComponent("system.caf"), sampleRate: 16_000, samples: [tracks.system])
        }
        let engine = FakeEngine("parakeet")
        try await TranscriptionCoordinator(
            engine: engine, onStop: { nil }, echoCanceller: factory
        ).transcribeNow(dir)
        return (dir, engine)
    }

    @Test("A LocalVQE that will not load leaves the raw tracks to be transcribed")
    func missingLibraryFallsBack() async throws {
        let (dir, engine) = try await Self.transcribe {
            throw EchoCancellationError.missingAsset(URL(fileURLWithPath: "/nowhere/liblocalvqe.dylib"))
        }
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        #expect(PostProcessor.readTranscript(dir)?.engine == "parakeet")
        #expect(engine.counts.heard.map(\.lastPathComponent) == ["mic.caf", "system.caf"])
        #expect(engine.counts.heard.allSatisfy { $0.deletingLastPathComponent().lastPathComponent
            == dir.lastPathComponent })
        let echo = try #require(SessionState.value(dir, "audio_echo_cancellation") as? [String: Any])
        #expect((echo["skipped"] as? String)?.contains("liblocalvqe") == true)
        let filter = try #require(SessionState.value(dir, "echo_filter") as? [String: Any])
        #expect(filter["mode"] as? String == "raw_audio")
        let log = try String(contentsOf: dir.appendingPathComponent("transcribe.log"), encoding: .utf8)
        #expect(log.contains("echo cancellation skipped"))
        #expect(SessionState.value(dir, SessionState.Key.transcriptionAttempts) == nil)
    }

    @Test("Echo cancellation failing partway still ends in a transcript of the raw tracks")
    func failurePartwayFallsBack() async throws {
        let (dir, engine) = try await Self.transcribe { try EchoCanceller(backend: BreaksPartway()) }
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        #expect(PostProcessor.readTranscript(dir) != nil)
        #expect(engine.counts.heard.count == 2)
        let echo = try #require(SessionState.value(dir, "audio_echo_cancellation") as? [String: Any])
        #expect((echo["skipped"] as? String)?.contains("non-finite") == true)
    }

    private static func echoRecord(_ dir: URL) throws -> [String: Any] {
        try #require(SessionState.value(dir, "audio_echo_cancellation") as? [String: Any])
    }

    private static func heardRaw(_ dir: URL, _ engine: FakeEngine) -> Bool {
        engine.counts.heard.map { $0.deletingLastPathComponent().lastPathComponent } == [
            dir.lastPathComponent, dir.lastPathComponent,
        ]
    }

    @Test("A call with no echo keeps the cancelled tracks, whatever the suppression")
    func noEchoKeepsCancelledTracks() async throws {
        let (dir, engine) = try await Self.transcribe(tracks: Self.call(echo: false)) {
            try EchoCanceller(backend: Scales(1))
        }
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let echo = try Self.echoRecord(dir)
        #expect(echo["echo_heard"] as? Bool == false)
        #expect(echo["fell_back_to_raw_audio"] == nil)
        #expect(!Self.heardRaw(dir, engine))
    }

    @Test("Echo the canceller took out keeps the cancelled tracks")
    func suppressedEchoKeepsCancelledTracks() async throws {
        let (dir, engine) = try await Self.transcribe(tracks: Self.call(echo: true)) {
            try EchoCanceller(backend: Scales(0.1))
        }
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let echo = try Self.echoRecord(dir)
        #expect(echo["echo_heard"] as? Bool == true)
        #expect(try #require(echo["suppression_db"] as? Double) < -15)
        #expect(echo["fell_back_to_raw_audio"] == nil)
        #expect(!Self.heardRaw(dir, engine))
        let filter = try #require(SessionState.value(dir, "echo_filter") as? [String: Any])
        #expect(filter["mode"] as? String == "residual_exact_phrases")
    }

    @Test("Echo the canceller left in sends the raw tracks to be transcribed, and says so")
    func unsuppressedEchoFallsBack() async throws {
        let (dir, engine) = try await Self.transcribe(tracks: Self.call(echo: true)) {
            try EchoCanceller(backend: Scales(1))
        }
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let echo = try Self.echoRecord(dir)
        #expect(echo["echo_heard"] as? Bool == true)
        #expect(try #require(echo["suppression_db"] as? Double) > -1)
        #expect(echo["fell_back_to_raw_audio"] as? Bool == true)
        #expect(Self.heardRaw(dir, engine))
        let filter = try #require(SessionState.value(dir, "echo_filter") as? [String: Any])
        #expect(filter["mode"] as? String == "raw_audio")
        let log = try String(contentsOf: dir.appendingPathComponent("transcribe.log"), encoding: .utf8)
        #expect(log.contains("echo cancellation left the echo in"))
    }

    /// The echo is taken out, and judged, over the microphone as recorded; the
    /// mute is left out of the mix made afterwards, so it moves neither. The
    /// cancelled copies start at the session's origin whatever offset the
    /// tracks had, and the raw ones a failed run goes back to keep theirs: the
    /// mute has to land on the same moments of both.
    @Test("A Meet mute is left out of the mix of the cancelled tracks and of the raw ones alike", arguments: [true, false])
    func muteOnCancelledAndRawTracks(cancelled: Bool) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-mute-aec-\(UUID().uuidString)", isDirectory: true)
        let dir = root.appendingPathComponent("session", isDirectory: true)
        let timeline = root.appendingPathComponent("meet", isDirectory: true)
        for url in [dir, timeline] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        // The far end talks two seconds in four from 1 s, we at 3–5, 11–13,
        // 19–21 and 27–29 s, both tracks a second into the session. Left out
        // from 10.9 to 13.1 s, no more than one turn of ours, and from 24 to 31.
        let tracks = Self.call(echo: true)
        let mic = dir.appendingPathComponent("mic.caf"), system = dir.appendingPathComponent("system.caf")
        try TestAudio.write(to: mic, sampleRate: 16_000, samples: [tracks.mic])
        try TestAudio.write(to: system, sampleRate: 16_000, samples: [tracks.system])
        let o = MeetSpeakersTests.origin
        try JSONSerialization.data(withJSONObject: ["origin_ms": o])
            .write(to: dir.appendingPathComponent("meta.json"))
        try """
        {"t":\(o + 10900),"meeting":"aaa","tab":"1","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":\(o + 14600),"meeting":"aaa","tab":"1","speaking":[]}
        {"t":\(o + 24000),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":\(o + 28000),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":\(o + 32500),"meeting":"aaa","tab":"1","speaking":[]}
        """.write(to: timeline.appendingPathComponent("\(o).jsonl"), atomically: true, encoding: .utf8)

        var audio = dir
        if cancelled {
            audio = try OfflineEchoAudio.prepare(
                microphone: .init(url: mic, offsetMs: 1000), system: .init(url: system, offsetMs: 1000), in: dir,
                cancellerFactory: { try EchoCanceller(backend: Scales(0.5)) }).directory
        }
        let offset = cancelled ? 0 : 1000
        // The far end's answer inside the mute comes back under our voice.
        let engine = FakeEngine("gemini", input: .mixed, answer: { _, _ in
            [(3.1, 4.9, "A"), (5.1, 6.9, "B"), (17.1, 18.9, "B"), (19.1, 20.9, "A"), (29.1, 30.9, "A")]
                .map { TranscriptSegment(start: $0.0, end: $0.1, text: "words", speaker: $0.2) }
        })
        let segments = try await TranscriptionInputs(
            session: dir, audio: audio,
            meta: SessionMeta(tracks: [
                .init(file: "mic.caf", speaker: "me", offsetMs: offset, channel: nil),
                .init(file: "system.caf", speaker: "them", offsetMs: offset, channel: nil),
            ], title: nil, attendees: [], app: nil),
            engine: engine, timeline: timeline
        ).mixed()

        let mix = try #require(engine.counts.heard.first)
        #expect(mix.deletingLastPathComponent().lastPathComponent == audio.lastPathComponent)
        #expect(try MeetSpeakersTests.peak(of: mix, from: 3.2, to: 4.8) > 0.01)
        #expect(try MeetSpeakersTests.peak(of: mix, from: 13.2, to: 14.8) > 0.05)
        #expect(try MeetSpeakersTests.peak(of: mix, from: 11.1, to: 12.9) < 0.003)
        #expect(try MeetSpeakersTests.peak(of: mix, from: 27.2, to: 28.8) < 0.003)
        #expect(try MeetSpeakersTests.peak(of: mix, from: 19.2, to: 20.8) > 0.01)
        #expect(segments.map(\.speaker) == ["me", "them", "them", "me", "them"])
    }

    // The real LocalVQE, through the same path a recording takes. Its
    // adaptive filter spans about one second: echo 50 ms late it takes out,
    // echo a second and a half late it cannot reach, and that call must go
    // back to the raw tracks. A LocalVQE build that suppresses less, or a
    // change in how a run is measured, fails one of the two; so does one
    // that reaches further back, which is no regression: move the delay.
    @Test(
        "LocalVQE takes out echo 50 ms late, and the cancelled tracks are kept",
        .enabled(if: LocalVQEGate.runs)
    )
    func localVQEKeepsCancelledTracks() async throws {
        let (dir, engine) = try await Self.transcribe(tracks: Self.call(echo: true)) { try EchoCanceller() }
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let echo = try Self.echoRecord(dir)
        #expect(echo["echo_heard"] as? Bool == true)
        #expect(try #require(echo["suppression_db"] as? Double) < EchoSuppression.failureThresholdDB - 5)
        #expect(echo["fell_back_to_raw_audio"] == nil)
        #expect(!Self.heardRaw(dir, engine))
    }

    @Test(
        "Echo too late for LocalVQE to reach sends the raw tracks to be transcribed",
        .enabled(if: LocalVQEGate.runs)
    )
    func localVQEOutOfReachFallsBack() async throws {
        // The far end talks six seconds in nine, so that most of its turns
        // carry their own echo 1.5 s late and its pauses still hold seconds
        // of bare floor.
        let tracks = Self.call(echo: true, delay: 24_000, talk: 6, pause: 3)
        let (dir, engine) = try await Self.transcribe(tracks: tracks) { try EchoCanceller() }
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let echo = try Self.echoRecord(dir)
        #expect(echo["echo_heard"] as? Bool == true)
        #expect(try #require(echo["suppression_db"] as? Double) > EchoSuppression.failureThresholdDB)
        #expect(echo["fell_back_to_raw_audio"] as? Bool == true)
        #expect(Self.heardRaw(dir, engine))
    }
}
