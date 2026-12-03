import Foundation
import Testing

@testable import amanu

struct RefillJudgeTests {
    private func line(_ start: Double, _ end: Double, _ speaker: String, _ text: String) -> Transcript.Segment {
        Transcript.Segment(speaker: speaker, start_ms: Int(start * 1000), end_ms: Int(end * 1000), text: text)
    }

    /// A hole 100–130 s: a filler where the far end spoke, the near end's own
    /// words labelled as the far end while the far end was quiet, the near
    /// end's filler, and a far-end turn running in from before.
    private var transcript: [Transcript.Segment] {
        [
            line(90, 101, "them A", "Ну и вот, значит"),
            line(104, 104.5, "them A", "Угу."),
            line(118, 124, "them A", "То есть такой теплый влить"),
            line(120, 120.4, "me", "Угу."),
            line(140, 142, "me", "Понятно."),
        ]
    }
    private let answer = [
        Transcript.Segment(speaker: "them", start_ms: 101_000, end_ms: 117_000, text: "Powiem panu tak, nie mam diagnozy."),
        Transcript.Segment(speaker: "them", start_ms: 125_000, end_ms: 129_000, text: "Dodatek do oleju."),
    ]

    @Test("Only the far end's lines inside the hole that the answer speaks over may go")
    func removable() {
        #expect(RefillJudge.removable(in: transcript, start: 100_000, end: 130_000, answer: answer) == [1])
    }

    @Test("The prompt numbers the lines that may go and the answer's, around the stretch")
    func prompt() {
        let prompt = RefillJudge.prompt(
            transcript, start: 100_000, end: 130_000, removable: [1], answer: answer)
        let lines = prompt.split(separator: "\n").map(String.init)
        #expect(lines.contains("[1:30] them A: Ну и вот, значит"))
        #expect(lines.contains("C1 [1:44] them A: Угу."))
        #expect(lines.contains("[1:58] them A: То есть такой теплый влить"))
        #expect(lines.contains("A2 [2:05] Dodatek do oleju."))
        let starts = try! #require(lines.firstIndex(of: ">>> the stretch 1:40–2:10 starts"))
        let ends = try! #require(lines.firstIndex(of: "<<< the stretch ends"))
        #expect(lines[starts + 1] == "C1 [1:44] them A: Угу.")
        #expect(lines[ends + 1] == "[2:20] me: Понятно.")
    }

    @Test("The splice takes the verdict's lines and ignores ids it was not offered")
    func splice() {
        let verdict = RefillJudge.Verdict(add: ["A2", "A2", "A7", "C1"], drop: ["C1", "C2", "A1", "x"])
        let spliced = RefillJudge.splice(transcript, removable: [1], answer: answer, verdict: verdict)
        #expect(spliced.added == 1 && spliced.dropped == 1)
        #expect(spliced.transcript.map(\.text) == [
            "Ну и вот, значит", "То есть такой теплый влить", "Угу.", "Dodatek do oleju.", "Понятно.",
        ])
    }

    @Test("A line is not dropped when nothing is added in its place")
    func dropAlone() {
        for add in [[], ["a1"], ["1"]] {
            let verdict = RefillJudge.Verdict(add: add, drop: ["C1"])
            let spliced = RefillJudge.splice(transcript, removable: [1], answer: answer, verdict: verdict)
            #expect(spliced.transcript.map(\.text) == transcript.map(\.text) && spliced.added == 0 && spliced.dropped == 0)
        }
    }

    @Test("A reply around the JSON is read; one without it is not")
    func verdict() {
        #expect(RefillJudge.verdict(in: #"Sure: {"add": ["A1"], "drop": [], "why": "new"} done"#)
            == RefillJudge.Verdict(add: ["A1"], drop: [], why: "new"))
        #expect(RefillJudge.verdict(in: "I can't tell.") == nil)
    }

    @Test("A model that answers nonsense hands the question to the next")
    func nextModel() async throws {
        let home = Home.withModels([
            FakeModel("claude-cli", answer: "no idea"),
            FakeModel("codex-cli", answer: #"{"add": ["A1"], "drop": ["C1"], "why": "x"}"#),
        ])
        let verdict = try await Home.$scoped.withValue(home) { try await RefillJudge.ask("prompt") }
        #expect(verdict == RefillJudge.Verdict(add: ["A1"], drop: ["C1"], why: "x"))
    }

    @Test("With summaries off nothing is asked")
    func summariesOff() async throws {
        let model = FakeModel("claude-cli", answer: #"{"add": [], "drop": []}"#)
        let home = Home.withModels([model])
        try home.writeConfig(["summary": ["enabled": false]])
        await Home.$scoped.withValue(home) {
            await #expect(throws: RefillJudge.Failure.self) { try await RefillJudge.ask("prompt") }
        }
        #expect(model.callCount == 0)
    }
}
