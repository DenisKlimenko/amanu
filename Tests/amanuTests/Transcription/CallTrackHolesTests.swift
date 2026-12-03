import Foundation
import Testing

@testable import amanu

struct CallTrackHolesTests {
    private func segment(_ start: Double, _ end: Double, words: Int, _ speaker: String = "them") -> Transcript.Segment {
        Transcript.Segment(
            speaker: speaker, start_ms: Int(start * 1000), end_ms: Int(end * 1000),
            text: Array(repeating: "słowo", count: words).joined(separator: " "))
    }

    @Test("A minute of loud call track with only fillers in it is a hole, on the session clock")
    func fillersOverLoudCallTrack() {
        let loud = Array(repeating: true, count: 300)
        // Speech at two words a second, except 120–180 s, which has two "Угу".
        let segments = stride(from: 0.0, to: 300, by: 10).filter { $0 < 120 || $0 >= 180 }
            .map { segment($0, $0 + 10, words: 20) }
            + [segment(130, 130.4, words: 1, "me"), segment(160, 160.4, words: 1, "me")]
        let holes = CallTrackHoles.find(in: segments, loud: loud, offset: 2)
        #expect(holes.count == 1)
        let hole = try! #require(holes.first)
        #expect(hole.lowerBound >= 2 + 100 && hole.lowerBound <= 2 + 125)
        #expect(hole.upperBound >= 2 + 175 && hole.upperBound <= 2 + 200)
    }

    @Test("A quiet call track is no hole, however few words the transcript has")
    func quietCallTrack() {
        let loud = (0..<300).map { $0 % 10 == 0 }
        #expect(CallTrackHoles.find(in: [], loud: loud, offset: 0).isEmpty)
    }

    @Test("Speech transcribed at an ordinary rate is no hole")
    func ordinarySpeech() {
        let loud = Array(repeating: true, count: 300)
        let segments = stride(from: 0.0, to: 300, by: 20).map { segment($0, $0 + 20, words: 25) }
        #expect(CallTrackHoles.find(in: segments, loud: loud, offset: 0).isEmpty)
    }

    @Test("A single turn lost is found by the second, shorter look, and a long hole only once")
    func shortHole() {
        let loud = Array(repeating: true, count: 400)
        // Two words a second everywhere but 100–125 s (a turn lost) and
        // 250–330 s (a minute lost).
        let segments = stride(from: 0.0, to: 400, by: 5)
            .filter { !(100..<125).contains($0) && !(250..<330).contains($0) }
            .map { segment($0, $0 + 5, words: 10) }
        let holes = CallTrackHoles.find(in: segments, loud: loud, offset: 0)
        #expect(holes.count == 2)
        let turn = try! #require(holes.first), minute = try! #require(holes.last)
        #expect(turn.lowerBound >= 95 && turn.upperBound <= 130)
        #expect(minute.lowerBound >= 230 && minute.upperBound <= 350)
    }

    @Test("A segment past either end of the call track is no crash")
    func segmentOutsideCallTrack() {
        let loud = Array(repeating: true, count: 100)
        let segments = [segment(-30, -20, words: 5), segment(500, 510, words: 5)]
        #expect(CallTrackHoles.find(in: segments, loud: loud, offset: 0).count == 1)
    }
}
