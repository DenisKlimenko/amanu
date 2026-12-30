import AVFoundation
import Foundation
import Testing

@testable import amanu

/// The Meet timeline is evidence about *who*, and like every other source of
/// names here it has to be refused when it is ambiguous. These tests are the
/// cases a real call produces: an indicator that lags the voice, a tile that
/// flickers during someone else's sentence, a reply too short for Meet to
/// notice, and a far end the timeline never saw.
struct MeetSpeakersTests {
    static let origin = 1_790_000_000_000

    private static func seg(_ speaker: String, _ start: Double, _ end: Double) -> Transcript.Segment {
        Transcript.Segment(
            speaker: speaker, start_ms: Int(start * 1000), end_ms: Int(end * 1000), text: speaker)
    }

    private static func turn(_ id: String, _ name: String?, _ start: Double, _ end: Double)
        -> MeetSpeakers.Turn {
        MeetSpeakers.Turn(
            id: id, name: name,
            startMs: origin + Int(start * 1000), endMs: origin + Int(end * 1000))
    }

    private static func events(_ json: String) -> [MeetSpeakers.Event] {
        json.split(separator: "\n").map {
            try! JSONDecoder().decode(MeetSpeakers.Event.self, from: Data($0.utf8))
        }
    }

    @Test("A state lasts until the next one, and never past the heartbeat")
    func turnsFromEvents() {
        let turns = MeetSpeakers.turns(from: Self.events("""
        {"t":1000,"speaking":[{"id":"a","name":"Ann"}]}
        {"t":3000,"speaking":[]}
        {"t":4000,"speaking":[{"id":"b","name":"Bob"}]}
        """))
        #expect(turns == [
            .init(id: "a", name: "Ann", startMs: 1000, endMs: 3000),
            .init(id: "b", name: "Bob", startMs: 4000, endMs: 4000 + MeetSpeakers.stale),
        ])
    }

    @Test("A state lasts until the next of its own call, however often another tab reports")
    func anotherTabDoesNotCutAState() {
        // One connection relays every Meet tab the browser has open, and a tab
        // waiting in its lobby keeps reporting nobody speaking: here between
        // every two reports of the call.
        let turns = MeetSpeakers.turns(from: Self.events("""
        {"t":1000,"meeting":"aaa-bbbb-ccc","speaking":[{"id":"a","name":"Ann"}]}
        {"t":2000,"meeting":"ddd-eeee-fff","speaking":[]}
        {"t":5000,"meeting":"aaa-bbbb-ccc","speaking":[{"id":"a","name":"Ann"}]}
        {"t":6000,"meeting":"ddd-eeee-fff","speaking":[]}
        {"t":9000,"meeting":"aaa-bbbb-ccc","speaking":[{"id":"b","name":"Bob"}]}
        {"t":10000,"meeting":"ddd-eeee-fff","speaking":[]}
        {"t":14000,"meeting":"ddd-eeee-fff","speaking":[]}
        """))
        // Ann's tile is lit from 1000 to 9000, whatever the other tab says in
        // between. Bob's last report is not made longer by the other tab's
        // later ones: it runs out at the heartbeat's limit.
        #expect(turns == [
            .init(id: "a", name: "Ann", startMs: 1000, endMs: 5000),
            .init(id: "a", name: "Ann", startMs: 5000, endMs: 9000),
            .init(id: "b", name: "Bob", startMs: 9000, endMs: 9000 + MeetSpeakers.stale),
        ])
    }

    @Test("A state lasts until the next of its own tab, even when another is on the same call")
    func aSecondTabOnTheSameCallDoesNotCutAState() {
        // The pre-join page of a meeting can stay open beside the joined call,
        // reporting the same meeting code with nobody speaking between every
        // two reports of the call.
        let turns = MeetSpeakers.turns(from: Self.events("""
        {"t":1000,"meeting":"aaa-bbbb-ccc","tab":"call","speaking":[{"id":"a","name":"Ann"}]}
        {"t":2000,"meeting":"aaa-bbbb-ccc","tab":"lobby","speaking":[]}
        {"t":5000,"meeting":"aaa-bbbb-ccc","tab":"call","speaking":[{"id":"a","name":"Ann"}]}
        {"t":6000,"meeting":"aaa-bbbb-ccc","tab":"lobby","speaking":[]}
        {"t":9000,"meeting":"aaa-bbbb-ccc","tab":"call","speaking":[]}
        """))
        #expect(turns == [
            .init(id: "a", name: "Ann", startMs: 1000, endMs: 5000),
            .init(id: "a", name: "Ann", startMs: 5000, endMs: 9000),
        ])
    }

    @Test("Two far-end voices get a letter each and their Meet names; ours are left alone")
    func namesTheFarEnd() throws {
        let segments = [
            Self.seg("me", 0, 5),
            Self.seg("them A", 6, 12),
            Self.seg("them B", 13, 18),
            Self.seg("them A", 19, 22),
        ]
        let turns = [
            Self.turn("d", "Daniel Craig", 6.3, 12.4),
            Self.turn("s", "Samantha Lee", 13.3, 18.5),
            // A stray flicker of Daniel's tile in the middle of Samantha.
            Self.turn("d", "Daniel Craig", 15.0, 15.3),
            Self.turn("d", "Daniel Craig", 19.3, 22.4),
        ]
        let result = try #require(MeetSpeakers.attribute(segments, turns: turns, originMs: Self.origin))
        #expect(result.segments.map(\.speaker) == ["me", "them A", "them B", "them A"])
        #expect(result.names == ["them A": "Daniel Craig", "them B": "Samantha Lee"])
    }

    @Test("Meet's letters replace the engine's, which can split one person in two")
    func mergesWhatDiarizationSplit() throws {
        let segments = [Self.seg("them A", 0, 4), Self.seg("them B", 5, 9)]
        let turns = [Self.turn("d", "Daniel", 0.2, 9.3)]
        let result = try #require(MeetSpeakers.attribute(segments, turns: turns, originMs: Self.origin))
        // One participant and nobody unplaced: plain "them", as a one-voice
        // far end has always been labelled.
        #expect(result.segments.map(\.speaker) == ["them", "them"])
        #expect(result.names == ["them": "Daniel"])
    }

    @Test("A reply too short for the indicator follows its voice")
    func shortReplyFollowsItsVoice() throws {
        let segments = [
            Self.seg("them A", 0, 6),
            Self.seg("them B", 7, 12),
            Self.seg("them A", 13, 13.4),
        ]
        let turns = [Self.turn("d", "Daniel", 0.3, 6.5), Self.turn("s", "Sam", 7.3, 12.5)]
        let result = try #require(MeetSpeakers.attribute(segments, turns: turns, originMs: Self.origin))
        #expect(result.segments.map(\.speaker) == ["them A", "them B", "them A"])
    }

    @Test("Two tiles lit at once settle nothing, and the unplaced stay a plain them")
    func crosstalkIsRefused() throws {
        // Different voices, so the second utterance lends the first nothing.
        let segments = [Self.seg("them A", 0, 4), Self.seg("them B", 5, 9)]
        let turns = [
            Self.turn("d", "Daniel", 0, 4),
            Self.turn("s", "Sam", 0, 4),
            Self.turn("s", "Sam", 5, 9),
        ]
        let result = try #require(MeetSpeakers.attribute(segments, turns: turns, originMs: Self.origin))
        #expect(result.segments.map(\.speaker) == ["them", "them A"])
        #expect(result.names == ["them A": "Sam"])
    }

    @Test("A timeline from another call changes nothing")
    func unrelatedTimeline() {
        let segments = [Self.seg("me", 0, 3), Self.seg("them", 4, 8)]
        let turns = [Self.turn("d", "Daniel", 600, 620)]
        #expect(MeetSpeakers.attribute(segments, turns: turns, originMs: Self.origin) == nil)
        #expect(MeetSpeakers.attribute(segments, turns: [], originMs: Self.origin) == nil)
    }

    @Test("Names land in speakers.json as Meet's, over a name somebody typed for the far end of an older transcript")
    func applyWritesSpeakers() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-meet-\(UUID().uuidString)", isDirectory: true)
        let session = root.appendingPathComponent("session", isDirectory: true)
        let timeline = root.appendingPathComponent("meet", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: timeline, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try JSONSerialization.data(withJSONObject: ["origin_ms": Self.origin])
            .write(to: session.appendingPathComponent("meta.json"))
        try SpeakerNames(speakers: [
            "them B": .init(name: "Саша", source: .manual),
        ]).write(to: session)
        try """
        {"t":\(Self.origin + 300),"speaking":[{"id":"d","name":"Daniel"}]}
        {"t":\(Self.origin + 5000),"speaking":[{"id":"s","name":"Sam"}]}
        {"t":\(Self.origin + 9000),"speaking":[]}
        """.write(to: timeline.appendingPathComponent("\(Self.origin).jsonl"),
                  atomically: true, encoding: .utf8)

        let result = try #require(MeetSpeakers.attribution(
            of: [Self.seg("them", 0, 4.5), Self.seg("them", 5, 8.5)],
            session: session, timeline: timeline))
        // A transcript asked for again is committed first, and its commit
        // keeps only the names a person gave; Meet's are written after it.
        try Data("gemini".utf8).write(to: session.appendingPathComponent(TranscriptVersions.requestFile))
        try TranscriptVersions.commit(
            Transcript(engine: "gemini", model: "gemini-3.5-transcribe", created_at: "2026-12-10T00:00:00Z",
                       segments: result.segments),
            to: session)
        MeetSpeakers.record(result, session: session, log: { _ in })

        #expect(result.segments.map(\.speaker) == ["them A", "them B"])
        let names = try #require(SpeakerNames.read(from: session))
        #expect(names.speakers["them A"]?.name == "Daniel")
        #expect(names.speakers["them A"]?.source == .meet)
        #expect(names.speakers["them B"]?.name == "Sam")
        #expect(names.speakers["them B"]?.source == .meet)
    }

    @Test("A name typed for the far end does not move to someone else when a new transcript reletters the call")
    func typedNameDoesNotMove() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-meet-\(UUID().uuidString)", isDirectory: true)
        let session = root.appendingPathComponent("session", isDirectory: true)
        let timeline = root.appendingPathComponent("meet", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: timeline, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try JSONSerialization.data(withJSONObject: ["origin_ms": Self.origin])
            .write(to: session.appendingPathComponent("meta.json"))
        try """
        {"t":\(Self.origin),"speaking":[{"id":"s","name":"Sam"}]}
        {"t":\(Self.origin + 1300),"speaking":[{"id":"d","name":"Daniel"}]}
        {"t":\(Self.origin + 5000),"speaking":[{"id":"s","name":"Sam"}]}
        {"t":\(Self.origin + 9000),"speaking":[]}
        """.write(to: timeline.appendingPathComponent("\(Self.origin).jsonl"),
                  atomically: true, encoding: .utf8)
        func transcribe(_ segments: [Transcript.Segment]) throws -> [Transcript.Segment] {
            let result = try #require(MeetSpeakers.attribution(of: segments, session: session, timeline: timeline))
            try TranscriptVersions.commit(
                Transcript(engine: "gemini", model: "gemini-3.5-transcribe", created_at: "2026-12-10T00:00:00Z",
                           segments: result.segments),
                to: session)
            MeetSpeakers.record(result, session: session, log: { _ in })
            return result.segments
        }

        // Daniel speaks first in the first transcript, so he is `them A`, and
        // Sam, `them B`, is renamed by hand.
        let first = try transcribe([Self.seg("them", 1.5, 4.5), Self.seg("them", 5, 8.5)])
        #expect(first.map(\.speaker) == ["them A", "them B"])
        PostProcessor.rename("them B", to: "Саша", in: session)

        // The second one hears Sam first, and the letters swap.
        try Data("gemini".utf8).write(to: session.appendingPathComponent(TranscriptVersions.requestFile))
        let second = try transcribe([Self.seg("them", 0, 1), Self.seg("them", 1.5, 4.5), Self.seg("them", 5, 8.5)])
        let names = try #require(SpeakerNames.read(from: session))
        #expect(second.map { names.name(for: $0.speaker) } == ["Sam", "Daniel", "Sam"])
    }

    @Test("Our mic is off from a muted report until the next of its tab, in a call somebody else spoke in")
    func mutedFromEvents() {
        #expect(MeetSpeakers.muted(from: Self.events("""
        {"t":1000,"meeting":"aaa","tab":"1","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":3000,"meeting":"aaa","tab":"1","speaking":[]}
        {"t":4000,"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":5000,"meeting":"zzz","tab":"2","speaking":[{"id":"m","name":"Me","self":true}],"muted":true}
        """), between: 0, and: 20_000) == [1000..<3000, 4000..<(4000 + MeetSpeakers.stale)])
        // Somebody spoke in this call, but before the recording began.
        #expect(MeetSpeakers.muted(from: Self.events("""
        {"t":1000,"meeting":"yyy","tab":"3","speaking":[{"id":"b","name":"Bob"}]}
        {"t":3000,"meeting":"yyy","tab":"3","speaking":[],"muted":true}
        """), between: 3000, and: 20_000) == [])
    }

    /// A second tab of the same call, as Meet's companion mode or a tab
    /// joined to present opens, sits muted while we talk in the first.
    @Test("A mute counts only while no tab of the call has the mic on")
    func muteNeedsEveryTabMuted() {
        #expect(MeetSpeakers.muted(from: Self.events("""
        {"t":1000,"meeting":"aaa","tab":"1","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":2000,"meeting":"aaa","tab":"2","speaking":[],"muted":true}
        {"t":4000,"meeting":"aaa","tab":"1","speaking":[]}
        {"t":6000,"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        """), between: 0, and: 20_000)
            == [1000..<4000, 2000..<4000, 6000..<(2000 + MeetSpeakers.stale), 6000..<(6000 + MeetSpeakers.stale)])
        // The second tab has the mic on twice inside the first's mute.
        #expect(MeetSpeakers.muted(from: Self.events("""
        {"t":1000,"meeting":"aaa","tab":"1","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":1500,"meeting":"aaa","tab":"2","speaking":[],"muted":true}
        {"t":2000,"meeting":"aaa","tab":"2","speaking":[]}
        {"t":3000,"meeting":"aaa","tab":"2","speaking":[],"muted":true}
        {"t":5000,"meeting":"aaa","tab":"2","speaking":[]}
        {"t":6000,"meeting":"aaa","tab":"2","speaking":[],"muted":true}
        {"t":9000,"meeting":"aaa","tab":"1","speaking":[]}
        """), between: 0, and: 20_000)
            == [1000..<2000, 3000..<5000, 6000..<9000, 1500..<2000, 3000..<5000, 6000..<9000])
        // We talk in the first tab, which is never muted, while the second sits
        // muted: no mute at all, in the first's quiet moments either.
        #expect(MeetSpeakers.muted(from: Self.events("""
        {"t":1000,"meeting":"aaa","tab":"main","speaking":[{"id":"a","name":"Ann"}]}
        {"t":1500,"meeting":"aaa","tab":"second","speaking":[],"muted":true}
        {"t":4000,"meeting":"aaa","tab":"main","speaking":[]}
        {"t":5500,"meeting":"aaa","tab":"second","speaking":[],"muted":true}
        {"t":8000,"meeting":"aaa","tab":"main","speaking":[{"id":"a","name":"Ann"}]}
        {"t":9500,"meeting":"aaa","tab":"second","speaking":[],"muted":true}
        {"t":12000,"meeting":"aaa","tab":"main","speaking":[]}
        """), between: 0, and: 14_000) == [])
    }

    /// The page Meet shows before joining reports its call every few seconds,
    /// with no mic state — left open beside the call, or opened again from
    /// the calendar while in it.
    @Test("The page before joining the same call does not cancel its mute")
    func lobbyBesideTheCallKeepsTheMute() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-meet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        {"t":1000,"meeting":"aaa-bbbb-ccc","tab":"call","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":2000,"meeting":"aaa-bbbb-ccc","tab":"lobby","speaking":[]}
        {"t":5000,"meeting":"aaa-bbbb-ccc","tab":"call","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":6000,"meeting":"aaa-bbbb-ccc","tab":"lobby","speaking":[]}
        {"t":9000,"meeting":"aaa-bbbb-ccc","tab":"call","speaking":[],"muted":true}
        {"t":10000,"meeting":"aaa-bbbb-ccc","tab":"lobby","speaking":[]}
        {"t":13000,"meeting":"aaa-bbbb-ccc","tab":"call","speaking":[]}
        {"t":14000,"meeting":"aaa-bbbb-ccc","tab":"lobby","speaking":[]}
        """.write(to: dir.appendingPathComponent("0.jsonl"), atomically: true, encoding: .utf8)
        #expect(MeetSpeakers.muted(in: dir, from: 0, to: 20_000) == [1000..<11_500])
        // Nor does it before it joins the call.
        #expect(MeetSpeakers.muted(from: Self.events("""
        {"t":1000,"meeting":"aaa","tab":"call","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":2000,"meeting":"aaa","tab":"lobby","speaking":[]}
        {"t":6000,"meeting":"aaa","tab":"lobby","speaking":[],"muted":true}
        {"t":9000,"meeting":"aaa","tab":"call","speaking":[]}
        """), between: 0, and: 20_000) == [1000..<9000, 6000..<9000])
    }

    @Test("A tab's next report ends its mute, even on the connection its worker opened after a restart")
    func muteEndsAcrossConnections() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-meet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let o = Self.origin
        try """
        {"t":\(o - 10000),"meeting":"aaa","tab":"1","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":\(o - 6000),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":\(o - 2000),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        """.write(to: dir.appendingPathComponent("\(o - 10000).jsonl"), atomically: true, encoding: .utf8)
        try """
        {"t":\(o),"meeting":"aaa","tab":"1","speaking":[]}
        {"t":\(o + 4000),"meeting":"aaa","tab":"1","speaking":[]}
        """.write(to: dir.appendingPathComponent("\(o).jsonl"), atomically: true, encoding: .utf8)

        #expect(MeetSpeakers.muted(in: dir, from: o - 20000, to: o + 20000)
            == [(o - 10000)..<(o - MeetSpeakers.unmuting)])
    }

    @Test("A mute still on when the recording ends is cut short where it ended, not where the recording does")
    func muteOutlastingTheTranscript() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-meet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let o = Self.origin
        try """
        {"t":\(o),"meeting":"aaa","tab":"1","speaking":[{"id":"a","name":"Ann"}],"muted":true}
        {"t":\(o + 3000),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":\(o + 6000),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":\(o + 9000),"meeting":"aaa","tab":"1","speaking":[]}
        """.write(to: dir.appendingPathComponent("\(o).jsonl"), atomically: true, encoding: .utf8)

        #expect(MeetSpeakers.muted(in: dir, from: o - 1000, to: o + 6000)
            == [o..<(o + 9000 - MeetSpeakers.unmuting)])
    }

    @Test("A session's mute is in seconds on its own clock, from a call somebody else spoke in")
    func mutedOnTheSessionClock() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-meet-\(UUID().uuidString)", isDirectory: true)
        let session = root.appendingPathComponent("session", isDirectory: true)
        let timeline = root.appendingPathComponent("meet", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: timeline, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Muted from 1 to 7 s in the call, reported every 1.5 s, with Daniel
        // speaking for the first 1.5; and a tab alone in another call, muted.
        let o = Self.origin
        try """
        {"t":\(o + 1000),"meeting":"aaa","tab":"1","speaking":[{"id":"d","name":"Daniel"}],"muted":true}
        {"t":\(o + 2500),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":\(o + 4000),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":\(o + 5500),"meeting":"aaa","tab":"1","speaking":[],"muted":true}
        {"t":\(o + 7000),"meeting":"aaa","tab":"1","speaking":[]}
        {"t":\(o + 8000),"meeting":"zzz","tab":"2","speaking":[],"muted":true}
        {"t":\(o + 10000),"meeting":"aaa","tab":"1","speaking":[]}
        {"t":\(o + 11000),"meeting":"zzz","tab":"2","speaking":[],"muted":true}
        """.write(to: timeline.appendingPathComponent("\(o).jsonl"), atomically: true, encoding: .utf8)

        // No origin, no clock to put the mute on.
        #expect(MeetSpeakers.muted(session: session, length: 12, timeline: timeline).isEmpty)
        try JSONSerialization.data(withJSONObject: ["origin_ms": o])
            .write(to: session.appendingPathComponent("meta.json"))
        #expect(MeetSpeakers.muted(session: session, length: 12, timeline: timeline) == [1.0..<5.5])
    }

    /// The loudest sample of a mono or stereo file between two moments.
    static func peak(of url: URL, from start: Double, to end: Double) throws -> Float {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let rate = file.processingFormat.sampleRate
        let frames = Int(start * rate)..<min(Int(buffer.frameLength), Int(end * rate))
        return (0..<Int(file.processingFormat.channelCount)).flatMap { channel in
            frames.map { abs(buffer.floatChannelData![channel][$0]) }
        }.max() ?? 0
    }

    /// What we said with the mic off in Meet is left out of the mix the
    /// engine hears, and what the far end said then is not, from the tracks
    /// as recorded and from a settled session's archive alike; the files on
    /// disk keep everything.
    @Test("The mix for transcription leaves the mic out while it was off in Meet, and only the mix")
    func mixLeavesTheMutedMicOut() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-meet-\(UUID().uuidString)", isDirectory: true)
        let timeline = root.appendingPathComponent("meet", isDirectory: true)
        try FileManager.default.createDirectory(at: timeline, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Muted from 2 to 6 s, with Daniel speaking: left out from 2 to 4.5.
        let o = Self.origin
        try """
        {"t":\(o + 2000),"meeting":"aaa","tab":"1","speaking":[{"id":"d","name":"Daniel"}],"muted":true}
        {"t":\(o + 6000),"meeting":"aaa","tab":"1","speaking":[]}
        """.write(to: timeline.appendingPathComponent("\(o).jsonl"), atomically: true, encoding: .utf8)

        func session(_ name: String, files: [String: String], channels: [String: Int]?) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var meta: [String: Any] = ["files": files, "origin_ms": o]
            if let channels { meta["audio_channels"] = channels }
            try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
            return dir
        }
        func heard(in dir: URL) async throws -> URL {
            let engine = FakeEngine("gemini", input: .mixed)
            let inputs = TranscriptionInputs(
                session: dir, audio: dir, meta: try SessionMeta.read(from: dir), engine: engine,
                timeline: timeline)
            _ = try await inputs.mixed()
            return try #require(engine.counts.heard.first)
        }
        // Our mic throughout, the far end from 3 to 3.6 s, inside the mute.
        let mic = { (frame: Int) -> Float in 0.5 * Float(sin(2 * .pi * 440 * Double(frame) / 48_000)) }
        let far = { (frame: Int) -> Float in (144_000..<172_800).contains(frame) ? mic(frame) : 0 }
        func expectMicLeftOut(of mix: URL) throws {
            #expect(try Self.peak(of: mix, from: 0.5, to: 1.8) > 0.3)
            #expect(try Self.peak(of: mix, from: 2.2, to: 2.9) < 0.01)
            #expect(try Self.peak(of: mix, from: 3.1, to: 3.5) > 0.3)
            #expect(try Self.peak(of: mix, from: 3.7, to: 4.3) < 0.01)
            #expect(try Self.peak(of: mix, from: 4.7, to: 7.5) > 0.3)
        }

        let tracks = try session("tracks", files: ["mic": "mic.caf", "system": "system.caf"], channels: nil)
        try TestAudio.write(to: tracks.appendingPathComponent("mic.caf"), seconds: 8) { _, f in mic(f) }
        try TestAudio.write(to: tracks.appendingPathComponent("system.caf"), seconds: 8) { _, f in far(f) }
        let recorded = try Data(contentsOf: tracks.appendingPathComponent("mic.caf"))
        let mix = try await heard(in: tracks)
        #expect(mix.lastPathComponent == TranscriptionInputs.mixedFile)
        try expectMicLeftOut(of: mix)
        #expect(try Data(contentsOf: tracks.appendingPathComponent("mic.caf")) == recorded)

        let aac: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 2,
        ]
        let settled = try session(
            "settled", files: ["mic": "audio.m4a", "system": "audio.m4a"], channels: ["mic": 0, "system": 1])
        try TestAudio.write(
            to: settled.appendingPathComponent("audio.m4a"), seconds: 8, channels: 2, settings: aac
        ) { channel, f in channel == 0 ? mic(f) : far(f) }
        let fromArchive = try await heard(in: settled)
        #expect(fromArchive.lastPathComponent == TranscriptionInputs.mixedFile)
        try expectMicLeftOut(of: fromArchive)

        // With nothing to leave out, the archive is the mix, as it always was.
        try FileManager.default.removeItem(at: fromArchive)
        try FileManager.default.removeItem(at: timeline.appendingPathComponent("\(o).jsonl"))
        #expect(try await heard(in: settled).lastPathComponent == "audio.m4a")
    }

    @Test("A call is in progress while the extension keeps reporting it, in any tab")
    func callsInProgress() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-calls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // One connection relays every Meet tab the browser has, so a single
        // file can hold two calls.
        try """
        {"t":\(Self.origin),"meeting":"aaa-bbbb-ccc","speaking":[]}
        {"t":\(Self.origin + 1000),"meeting":"pgo-onxr-iue","speaking":[{"id":"d","name":"Daniel"}]}
        {"t":\(Self.origin + 20_000),"meeting":"pgo-onxr-iue","speaking":[]}
        """.write(to: dir.appendingPathComponent("\(Self.origin).jsonl"),
                  atomically: true, encoding: .utf8)
        func at(_ ms: Int) -> Date {
            Date(timeIntervalSince1970: Double(Self.origin + ms) / 1000)
        }

        func codes(at ms: Int) -> Set<String> {
            Set(MeetSpeakers.callsInProgress(in: dir, at: at(ms)).map(\.code))
        }
        #expect(codes(at: 3000) == ["aaa-bbbb-ccc", "pgo-onxr-iue"])
        #expect(codes(at: 22_000) == ["pgo-onxr-iue"])
        #expect(codes(at: 20_000 + MeetSpeakers.stale + 1) == [])
    }

    @Test("A call's title is Meet's, read from the tab, and never just its code")
    func callTitles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-titles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try """
        {"t":\(Self.origin),"meeting":"aaa-bbbb-ccc","title":"Meet - aaa-bbbb-ccc","speaking":[]}
        {"t":\(Self.origin + 1000),"meeting":"pgo-onxr-iue","title":"Meet - Sprint demo","speaking":[]}
        {"t":\(Self.origin + 2000),"meeting":"aaa-bbbb-ccc","title":"Meet - Team sync","speaking":[]}
        """.write(to: dir.appendingPathComponent("\(Self.origin).jsonl"),
                  atomically: true, encoding: .utf8)

        // The most recent report first, and its title for the call.
        #expect(MeetSpeakers.callsInProgress(
            in: dir, at: Date(timeIntervalSince1970: Double(Self.origin + 3000) / 1000)) == [
            .init(code: "aaa-bbbb-ccc", title: "Team sync"),
            .init(code: "pgo-onxr-iue", title: "Sprint demo"),
        ])
        #expect(MeetSpeakers.title(fromTab: "Meet - Office hours", code: "pgo-onxr-iue")
            == "Office hours")
        #expect(MeetSpeakers.title(fromTab: "Meet - pgo-onxr-iue", code: "pgo-onxr-iue") == nil)
        #expect(MeetSpeakers.title(fromTab: "Meet", code: "pgo-onxr-iue") == nil)
        #expect(MeetSpeakers.title(fromTab: "Google Meet", code: "pgo-onxr-iue") == nil)
        #expect(MeetSpeakers.title(fromTab: nil, code: "pgo-onxr-iue") == nil)
    }

    @Test("The host writes each framed message as one line, and skips what isn't JSON")
    func hostFraming() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-host-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pipe = Pipe()
        func frame(_ text: String) -> Data {
            var length = UInt32(text.utf8.count).littleEndian
            return Data(bytes: &length, count: 4) + Data(text.utf8)
        }
        pipe.fileHandleForWriting.write(
            frame(#"{"t":1,"speaking":[{"id":"a","name":"Ann\nLee"}]}"#)
                + frame("not json")
                + frame(#"{"t":2,"speaking":[]}"#))
        try pipe.fileHandleForWriting.close()

        try MeetHost.serve(
            input: pipe.fileHandleForReading, directory: dir,
            now: Date(timeIntervalSince1970: 1_790_000_000))

        let file = dir.appendingPathComponent("1790000000000.jsonl")
        let lines = try String(contentsOf: file, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == 2)
        let events = lines.compactMap {
            try? JSONDecoder().decode(MeetSpeakers.Event.self, from: Data($0.utf8))
        }
        #expect(events.map(\.t) == [1, 2])
        #expect(events.first?.speaking.first?.name == "Ann\nLee")
    }

    @Test("A new connection leaves earlier timelines alone, however old")
    func hostKeepsOldTimelines() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-host-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = dir.appendingPathComponent("1690000000000.jsonl")
        try Data(#"{"t":1690000000000,"speaking":[]}"#.utf8).write(to: old)
        // Old by its modification date too, so retention by either is caught.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_690_000_000)], ofItemAtPath: old.path)

        let pipe = Pipe()
        try pipe.fileHandleForWriting.close()
        try MeetHost.serve(
            input: pipe.fileHandleForReading, directory: dir,
            now: Date(timeIntervalSince1970: 1_790_000_000))

        #expect(FileManager.default.fileExists(atPath: old.path))
    }
}
