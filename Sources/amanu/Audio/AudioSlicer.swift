import AVFoundation
import Foundation

/// Cuts one audio file into consecutive pieces small enough to upload.
///
/// This exists for OpenAI, which refuses anything over 25 MB per request — a
/// limit an hour-long meeting passes at the mix's own bitrate. Nobody should
/// have to know that, so the engine slices, transcribes each piece, and shifts
/// the timings back onto the session's clock; the transcript comes out looking
/// like one pass.
///
/// The pieces are written frame by frame through `AVAudioFile` rather than by
/// `AVAssetExportSession`, for the reason `AudioMixer` explains at length: the
/// export path makes macOS ask for Photos and Music access, which is an
/// absurd thing for a meeting recorder to do.
enum AudioSlicer {
    struct Slice: Sendable {
        let url: URL
        /// Where this piece starts in the source, in seconds. What gets added
        /// back to every timestamp the engine returns for it.
        let offset: TimeInterval
    }

    enum SliceError: Error, CustomStringConvertible {
        case unreadable(URL, Error?)
        case unwritable(URL, Error)

        var description: String {
            switch self {
            case .unreadable(let url, let error):
                return "can't read \(url.lastPathComponent)"
                    + (error.map { ": \($0)" } ?? "")
            case .unwritable(let url, let error):
                return "can't write \(url.lastPathComponent): \(error)"
            }
        }
    }

    /// Split `source` into pieces of at most `seconds` each, written into
    /// `directory`. A source already short enough is not copied — the single
    /// slice points at the original file, so the common case touches no disk.
    static func slice(
        _ source: URL,
        every seconds: TimeInterval,
        into directory: URL
    ) async throws -> [Slice] {
        try await Task.detached(priority: .utility) {
            try sliceNow(source, every: seconds, into: directory)
        }.value
    }

    /// How long each piece may be for a file of this size to fit under
    /// `limit`, at the source's own average bitrate. Returns nil when the
    /// whole thing already fits.
    ///
    /// The average is honest enough for speech at a constant bitrate, and the
    /// margin below covers the variation that is left: a piece that comes back
    /// slightly over the limit costs the whole transcription, and a piece 15%
    /// shorter than it had to be costs nothing at all.
    static func sliceLength(
        bytes: Int64,
        duration: TimeInterval,
        limit: Int64,
        margin: Double = 0.85
    ) -> TimeInterval? {
        guard bytes > limit, duration > 0, bytes > 0 else { return nil }
        let allowed = Double(limit) * margin
        let seconds = duration * allowed / Double(bytes)
        // Never below a minute: a limit that small means the numbers are wrong,
        // and hundreds of tiny uploads is not a better failure than one refusal.
        return max(60, seconds)
    }

    /// A new AAC file at `url` for audio in `format`: at 64 kbit/s, the rate
    /// pieces have always been cut at, from 32 kHz up, and at the encoder's
    /// own choice below that. Apple's encoder refuses 64 for 16 kHz mono,
    /// the rate offline echo cancellation hands the mix over at, which failed
    /// every such meeting long enough to be cut on its first piece, and every
    /// stretch of a shorter one asked for again. The mix itself is written at
    /// the encoder's choice, so a piece at the same choice is as big as the
    /// stretch of mix it came from, which OpenAI's piece length counts on.
    ///
    /// Upstream asks 32 kbit/s a channel below 32 kHz and 64 above, and
    /// retries without a bitrate when that is refused. That would double
    /// every piece of a stereo archive sent again, and pieces of a 16 kHz mix
    /// at 32 come out a third bigger than the mix's own rate predicts.
    static func aacFile(forWriting url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
        ]
        if format.sampleRate >= 32_000 { settings[AVEncoderBitRateKey] = 64_000 }
        return try AVAudioFile(
            forWriting: url, settings: settings,
            commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }

    // MARK: -

    private static func sliceNow(
        _ source: URL,
        every seconds: TimeInterval,
        into directory: URL
    ) throws -> [Slice] {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: source)
        } catch {
            throw SliceError.unreadable(source, error)
        }
        let format = file.processingFormat
        let rate = format.sampleRate
        guard file.length > 0, rate > 0 else { throw SliceError.unreadable(source, nil) }

        let duration = Double(file.length) / rate
        guard duration > seconds else { return [Slice(url: source, offset: 0)] }

        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)

        let sliceFrames = AVAudioFramePosition(seconds * rate)
        // A second at a time, like the mixer: small enough that a long meeting
        // never holds more than a few hundred kilobytes of audio in memory.
        let blockFrames = AVAudioFrameCount(rate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else {
            throw SliceError.unreadable(source, nil)
        }

        var slices: [Slice] = []
        var index = 0
        while file.framePosition < file.length {
            let start = file.framePosition
            let url = directory.appendingPathComponent(
                "slice-\(String(format: "%03d", index)).m4a")
            guard try copy(sliceFrames, of: file, through: buffer, to: url) > 0 else { break }
            slices.append(Slice(url: url, offset: Double(start) / rate))
            index += 1
        }
        return slices
    }

    /// The stretch `from`–`to` seconds of `source`, written to `url`: what a
    /// piece that came back wrong is asked for again by, in parts.
    static func excerpt(
        _ source: URL, from start: TimeInterval, to end: TimeInterval, into url: URL
    ) async throws {
        try await Task.detached(priority: .utility) {
            let file: AVAudioFile
            do {
                file = try AVAudioFile(forReading: source)
            } catch {
                throw SliceError.unreadable(source, error)
            }
            let rate = file.processingFormat.sampleRate
            guard rate > 0, let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate))
            else { throw SliceError.unreadable(source, nil) }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            file.framePosition = min(file.length, AVAudioFramePosition(start * rate))
            let frames = AVAudioFramePosition((end - start) * rate)
            guard try copy(frames, of: file, through: buffer, to: url) > 0 else {
                throw SliceError.unreadable(source, nil)
            }
        }.value
    }

    /// Up to `frames` of `file`, from where it stands, into a new piece at
    /// `url`. Returns how many were written; none leaves no file behind.
    private static func copy(
        _ frames: AVAudioFramePosition,
        of file: AVAudioFile,
        through buffer: AVAudioPCMBuffer,
        to url: URL
    ) throws -> AVAudioFramePosition {
        try? FileManager.default.removeItem(at: url)
        let output: AVAudioFile
        do {
            output = try aacFile(forWriting: url, format: file.processingFormat)
        } catch {
            throw SliceError.unwritable(url, error)
        }

        var written: AVAudioFramePosition = 0
        while written < frames, file.framePosition < file.length {
            let wanted = AVAudioFrameCount(min(
                AVAudioFramePosition(buffer.frameCapacity), frames - written))
            buffer.frameLength = 0
            do {
                try file.read(into: buffer, frameCount: wanted)
            } catch {
                throw SliceError.unreadable(file.url, error)
            }
            guard buffer.frameLength > 0 else { break }
            do {
                try output.write(from: buffer)
            } catch {
                throw SliceError.unwritable(url, error)
            }
            written += AVAudioFramePosition(buffer.frameLength)
        }
        if written == 0 { try? FileManager.default.removeItem(at: url) }
        return written
    }

    /// How many whole seconds of `from`–`to` in `source` peak at speech
    /// level (`AudioLevel.speechThreshold`).
    static func audibleSeconds(
        in source: URL, from start: TimeInterval, to end: TimeInterval
    ) async throws -> Int {
        try await audibleEachSecond(in: source, from: start, to: end).count { $0 }
    }

    /// Whether each second of `from`–`to` in `source` peaks at speech level.
    static func audibleEachSecond(
        in source: URL, from start: TimeInterval = 0, to end: TimeInterval = .infinity
    ) async throws -> [Bool] {
        try await Task.detached(priority: .utility) {
            let file: AVAudioFile
            do {
                file = try AVAudioFile(forReading: source)
            } catch {
                throw SliceError.unreadable(source, error)
            }
            let rate = file.processingFormat.sampleRate
            guard rate > 0, let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate))
            else { throw SliceError.unreadable(source, nil) }
            file.framePosition = min(file.length, AVAudioFramePosition(start * rate))
            let last = end.isFinite ? min(file.length, AVAudioFramePosition(end * rate)) : file.length
            var seconds: [Bool] = []
            while file.framePosition < last {
                buffer.frameLength = 0
                do {
                    try file.read(into: buffer, frameCount: AVAudioFrameCount(
                        min(AVAudioFramePosition(buffer.frameCapacity), last - file.framePosition)))
                } catch {
                    throw SliceError.unreadable(source, error)
                }
                guard buffer.frameLength > 0 else { break }
                seconds.append((AudioLevel.peak(of: buffer) ?? 0) > AudioLevel.speechThreshold)
            }
            return seconds
        }.value
    }

    /// How long `url` plays, in seconds; nil when it cannot be read.
    static func duration(of url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url),
              file.processingFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }
}
