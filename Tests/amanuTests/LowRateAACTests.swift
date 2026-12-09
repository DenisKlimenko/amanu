import AVFoundation
import Foundation
import Testing

@testable import amanu

/// Offline echo cancellation hands the mix over at LocalVQE's 16 kHz, and
/// Apple's AAC encoder refuses 64 kbit/s for 16 kHz mono ('!dat', 560226676).
/// A writer that asks for it anyway fails on the first piece, every time, and
/// the meeting is never transcribed.
struct LowRateAACTests {
    private static func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-low-rate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func seconds(of url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// 8 kHz as well as 16, because the encoder's limits move with the rate:
    /// the 32 kbit/s 16 kHz mono takes is refused at 8.
    @Test("A low-rate mono mix is cut into pieces", arguments: [16_000.0, 8_000.0])
    func lowRateMixIsSliced(rate: Double) async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mix = dir.appendingPathComponent("mixed.caf")
        try TestAudio.writeTone(to: mix, seconds: 5, frequency: 440, sampleRate: rate)

        let slices = try await AudioSlicer.slice(
            mix, every: 2, into: dir.appendingPathComponent("pieces"))

        #expect(slices.map(\.offset) == [0, 2, 4])
        for slice in slices {
            #expect(slice.url.pathExtension == "m4a")
            #expect(try AVAudioFile(forReading: slice.url).processingFormat.sampleRate == rate)
        }
        let total = try slices.map { try Self.seconds(of: $0.url) }.reduce(0, +)
        #expect(abs(total - 5) < 0.1)
    }

    /// OpenAI's piece length comes from the mix's own bytes a second, and the
    /// mix is encoded at the encoder's own choice. Pieces encoded richer than
    /// that come back over the limit they were cut for, and a request over
    /// it is refused for good.
    @Test("Pieces of a 16 kHz mix stay under the limit they were cut for")
    func lowRatePiecesFitTheirLimit() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cleaned = dir.appendingPathComponent("mic.caf")
        // Speech-like enough for the encoder to spend its bits: a tone under
        // a hash of the frame number, which is noise that comes out the same
        // every run.
        try TestAudio.write(to: cleaned, seconds: 300, sampleRate: 16_000) { _, frame in
            var x = UInt32(truncatingIfNeeded: frame) &* 2_654_435_761
            x ^= x >> 15
            x = x &* 0x2C1B_3C6D
            x ^= x >> 12
            let noise = Float(x) / Float(UInt32.max) - 0.5
            return 0.2 * Float(sin(2 * .pi * 300 * Double(frame) / 16_000)) + 0.1 * noise
        }
        let mix = dir.appendingPathComponent("mixed.m4a")
        try await AudioMixer.mix([.init(url: cleaned, offset: 0)], to: mix)
        let bytes = try #require(
            try FileManager.default.attributesOfItem(atPath: mix.path)[.size] as? Int64)
        let limit = bytes / 2
        let duration = try #require(AudioSlicer.duration(of: mix))

        let length = try #require(AudioSlicer.sliceLength(
            bytes: bytes, duration: duration, limit: limit))
        let slices = try await AudioSlicer.slice(
            mix, every: length, into: dir.appendingPathComponent("pieces"))

        #expect(slices.count == 3)
        for slice in slices {
            let size = try #require(
                try FileManager.default.attributesOfItem(atPath: slice.url.path)[.size] as? Int64)
            #expect(size <= limit, "\(slice.url.lastPathComponent): \(size) bytes, limit \(limit)")
        }
    }

    @Test("A stretch of a 16 kHz mix can be asked for again")
    func lowRateExcerpt() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mix = dir.appendingPathComponent("mixed.caf")
        try TestAudio.writeTone(to: mix, seconds: 5, frequency: 440, sampleRate: 16_000)
        let excerpt = dir.appendingPathComponent("hole-0.m4a")

        try await AudioSlicer.excerpt(mix, from: 1, to: 3, into: excerpt)

        #expect(abs(try Self.seconds(of: excerpt) - 2) < 0.1)
    }

    /// The archive is written at the faster track's rate, so a recording whose
    /// tracks are both 16 kHz — a headset microphone and no call audio — keeps
    /// a 16 kHz archive, and its channels are what a second attempt reads.
    @Test("A channel of a 16 kHz archive is pulled out on its own")
    func lowRateArchiveChannel() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appendingPathComponent("audio.m4a")
        try TestAudio.write(
            to: archive, seconds: 3, sampleRate: 16_000, channels: 2,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000.0,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 64_000,
            ]
        ) { channel, frame in
            Float(channel + 1) * 0.2 * Float(sin(2 * .pi * 440 * Double(frame) / 16_000))
        }
        let call = dir.appendingPathComponent("call.m4a")

        try AudioChannelExtractor.extract(channel: 1, from: archive, to: call)

        let file = try AVAudioFile(forReading: call)
        #expect(file.processingFormat.channelCount == 1)
        #expect(file.processingFormat.sampleRate == 16_000)
    }
}
