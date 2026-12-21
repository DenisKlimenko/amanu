import Testing
@testable import amanu

/// The measure on per-hop energies, for the minutes that are hard to judge.
struct EchoSuppressionTests {
    private struct Call {
        var microphone: [Float] = [], cleaned: [Float] = [], reference: [Float] = []
        var measured: EchoSuppression {
            EchoSuppression(microphone: microphone, cleaned: cleaned, reference: reference)
        }
    }

    private enum Minute { case echoRemoved, noEcho, talkOver, talkOverNoEcho }

    /// One minute: the far end plays two seconds in four, the person at the
    /// Mac talks in every other gap, echo at −40 dBFS over a −70 dBFS floor.
    private func add(_ kind: Minute, to call: inout Call, floor: Float = 1e-7) {
        for hop in 0..<EchoSuppression.hopsPerMinute {
            let farPlays = hop % 250 < 125
            let nearTalks = farPlays ? (kind == .talkOver || kind == .talkOverNoEcho) : hop % 500 < 250
            let near: Float = nearTalks ? 3e-3 : 0
            let echo: Float = farPlays && (kind == .echoRemoved || kind == .talkOver) ? 1e-4 : 0
            call.microphone.append(floor + near + echo)
            call.cleaned.append(floor + near)
            call.reference.append(farPlays ? 1e-2 : 0)
        }
    }

    @Test("A minute of talking over the far end does not outweigh an hour of echo removed")
    func talkOverMinuteDoesNotFailCall() {
        var call = Call()
        for _ in 0..<59 { add(.echoRemoved, to: &call) }
        add(.talkOver, to: &call)
        #expect(call.measured.echoHeard)
        #expect(!call.measured.failed)
    }

    @Test("A minute of talking over the far end does not make a headphones call sound like echo")
    func talkOverMinuteIsNotEcho() {
        var call = Call()
        for _ in 0..<59 { add(.noEcho, to: &call) }
        add(.talkOverNoEcho, to: &call)
        #expect(!call.measured.echoHeard)
    }

    @Test("Noise that starts mid-call on a headphones call is not echo")
    func noiseStartingMidCallIsNotEcho() {
        var call = Call()
        for _ in 0..<5 { add(.noEcho, to: &call) }
        // A vacuum at −39 dBFS for the last six minutes, on the microphone
        // whether the far end plays or not, and left in by the canceller.
        for _ in 0..<6 { add(.noEcho, to: &call, floor: 1.26e-4) }
        #expect(!call.measured.echoHeard)
        #expect(!call.measured.failed)
    }

    @Test("A microphone that is exact zeros between words has no floor to hear echo over")
    func digitalSilenceIsNotAFloor() {
        var call = Call()
        for _ in 0..<10 { add(.noEcho, to: &call, floor: 0) }
        for i in call.microphone.indices where call.reference[i] > 0 {
            call.microphone[i] = 1e-9
            call.cleaned[i] = 1e-9
        }
        #expect(!call.measured.echoHeard)
    }
}
