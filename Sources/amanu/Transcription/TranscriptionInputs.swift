import AVFoundation
import Foundation

/// The three ways a session's audio is handed to an engine — one call per
/// track, one aligned stereo file, one mix — each turning what comes back
/// into segments on the session's clock with me/them already decided.
///
/// `audio` is where the tracks are read from, which is not always the session
/// folder: with offline echo cancellation it is a hidden folder of cleaned
/// copies. The log is always the session's own.
struct TranscriptionInputs {
    /// The single mixed-down file used by engines that cannot consume the two
    /// channels directly. Derived from the tracks and regenerated when absent.
    static let mixedFile = "mixed.m4a"
    static let multichannelFile = "multichannel.m4a"
    static let multichannelTemporary = "multichannel.tmp.m4a"

    let session: URL
    let audio: URL
    let meta: SessionMeta
    let engine: TranscriptionEngine
    var diarizer: DiarizationEngine?
    /// Where the Meet extension's reports are, for when our mic was off.
    var timeline = MeetSpeakers.directory

    func segments() async throws -> [Transcript.Segment] {
        switch engine.input {
        case .perTrack: return try await perTrack()
        case .multichannel: return try await multichannel()
        case .mixed: return try await mixed()
        }
    }

    private func log(_ message: String) {
        appendSessionLog(message, to: session)
    }

    /// Whether both tracks live in one stereo archive, one channel each —
    /// which is what a settled session is.
    private var sharedArchive: Bool {
        meta.tracks.count == 2
            && meta.tracks.allSatisfy { $0.file == meta.tracks[0].file && $0.channel != nil }
    }

    /// One aligned stereo input. One-based channel labels from the engine
    /// carry the side directly (`1A` is mic, `2A` is system), so this path does
    /// no envelope comparison and remains correct when the raw mic contains a
    /// quieter acoustic copy of the far end.
    func multichannel() async throws -> [Transcript.Segment] {
        let dir = audio
        // An imported file has no "my side" and "their side" — it is one
        // ordinary mixed recording. Hand its mono source to a diarizing engine
        // as-is, and keep the engine's A/B labels rather than interpreting
        // their first character as a channel number.
        if meta.isSingleSource, let source = meta.tracks.first {
            let file = dir.appendingPathComponent(source.file)
            log("transcribing \(source.file) (\(engine.name))")
            return try await engine.transcribe(file).map { segment in
                Transcript.Segment(
                    speaker: segment.speaker ?? "speaker",
                    start_ms: Int(segment.start * 1000),
                    end_ms: Int(segment.end * 1000),
                    text: segment.text)
            }
        }

        let sharedArchive = sharedArchive
        let file = sharedArchive
            ? dir.appendingPathComponent(meta.tracks[0].file)
            : dir.appendingPathComponent(Self.multichannelFile)

        if !sharedArchive && !FileManager.default.fileExists(atPath: file.path) {
            let temporary = dir.appendingPathComponent(Self.multichannelTemporary)
            let mic = meta.track(for: "me").map {
                TrackCompressor.StereoTrack(
                    url: dir.appendingPathComponent($0.file), offsetMs: $0.offsetMs)
            }
            let system = meta.track(for: "them").map {
                TrackCompressor.StereoTrack(
                    url: dir.appendingPathComponent($0.file), offsetMs: $0.offsetMs)
            }
            log("aligning tracks → \(Self.multichannelFile)")
            do {
                try await Task.detached(priority: .utility) {
                    _ = try TrackCompressor.encodeStereo(
                        mic: mic, system: system, to: temporary)
                    try? FileManager.default.removeItem(at: file)
                    try FileManager.default.moveItem(at: temporary, to: file)
                }.value
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw error
            }
        }

        log("transcribing \(file.lastPathComponent) (\(engine.name))")
        return MultichannelSpeakerLabels.map(try await engine.transcribe(file))
    }

    /// One pass per track, speaker taken from the track itself.
    func perTrack() async throws -> [Transcript.Segment] {
        let dir = audio
        // A track of its own that is not on disk at all is a silent side as
        // much as an empty one is: the microphone can fall back to raw
        // capture and leave no mic.caf behind, and the mixer and the
        // archiver already read a missing track as silence. Only when no
        // side has any audio is the recording itself gone. A channel of a
        // shared archive is different: the archive missing is the whole
        // recording missing, and says so below.
        let missing = meta.tracks.filter {
            $0.channel == nil
                && !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.file).path)
        }
        let heard = meta.tracks.contains { track in
            let url = dir.appendingPathComponent(track.file)
            return FileManager.default.fileExists(atPath: url.path)
                && (track.channel != nil || !Self.holdsNoAudio(url))
        }
        if let gone = missing.first, !heard {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [
                NSFilePathErrorKey: dir.appendingPathComponent(gone.file).path,
            ])
        }

        var merged: [Transcript.Segment] = []
        for track in meta.tracks {
            let storedAudio = dir.appendingPathComponent(track.file)
            if track.channel == nil, missing.contains(where: { $0.file == track.file }) {
                log("\(track.file) is not in the folder — \(track.speaker) is silent in this "
                    + "recording")
                continue
            }
            guard FileManager.default.fileExists(atPath: storedAudio.path) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: storedAudio.path])
            }
            // The recorders create their files when recording starts, so a
            // side that never delivered a buffer — a system tap that was
            // never granted, a microphone that died at once — leaves a track
            // with a header and no audio. That is a silent side, not a broken
            // recording: the engines call a file with no frames unreadable,
            // and unreadable is permanent, so one empty track used to retire
            // the whole meeting on its first attempt.
            if track.channel == nil, Self.holdsNoAudio(storedAudio) {
                log("\(track.file) holds no audio — \(track.speaker) is silent in this recording")
                continue
            }

            var file = storedAudio
            var temporary: URL?
            if let channel = track.channel {
                let extracted = FileManager.default.temporaryDirectory
                    .appendingPathComponent("amanu-\(UUID().uuidString)-channel-\(channel).m4a")
                do {
                    try await Task.detached(priority: .utility) {
                        try AudioChannelExtractor.extract(
                            channel: channel, from: storedAudio, to: extracted)
                    }.value
                    file = extracted
                    temporary = extracted
                } catch {
                    try? FileManager.default.removeItem(at: extracted)
                    log("could not extract \(track.speaker) channel in \(track.file): \(error)")
                    throw error
                }
            }

            log("transcribing \(track.file)\(track.channel.map { " channel \($0)" } ?? "") "
                + "(\(engine.name))")
            // Frames of nothing but zeros are as silent as no frames, and an
            // engine handed them invents text (e.g. Whisper writing "Thank you."
            // every 30 s on a muted system tap, #69). Checked after channel
            // extraction so archived stereo audio.m4a benefits too.
            let candidate = file
            let isSilent = await Task.detached(priority: .utility) {
                Self.holdsOnlySilence(candidate)
            }.value
            if isSilent {
                if let temporary { try? FileManager.default.removeItem(at: temporary) }
                log("\(track.file)\(track.channel.map { " channel \($0)" } ?? "") is digital silence "
                    + "— \(track.speaker) is silent in this recording")
                continue
            }
            // A failed track must not turn into a successful partial transcript:
            // successful completion allows the original audio to be discarded.
            let segments: [TranscriptSegment]
            do {
                segments = try await engine.transcribe(file)
            } catch {
                if let temporary { try? FileManager.default.removeItem(at: temporary) }
                log("could not transcribe \(track.file): \(error)")
                throw error
            }
            var labels: [String]?
            if track.speaker == "them", !segments.isEmpty, let diarizer {
                let voices = await diarizer.voices(in: file)
                if !voices.isEmpty {
                    labels = DiarizationAlignment.labels(
                        for: segments, voices: voices, side: track.speaker)
                    log("local diarization heard \(Set(voices.map(\.id)).count) "
                        + "voice(s) on \(track.file)")
                }
            }
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
            let offset = TimeInterval(track.offsetMs) / 1000
            merged += segments.enumerated().map { index, segment in
                Transcript.Segment(
                    speaker: labels?[index] ?? track.speaker,
                    start_ms: Int((segment.start + offset) * 1000),
                    end_ms: Int((segment.end + offset) * 1000),
                    text: segment.text
                )
            }
        }
        return merged
    }

    /// A track that exists but has nothing in it: no bytes at all, or a
    /// header and no frames.
    static func holdsNoAudio(_ url: URL) -> Bool {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if bytes == 0 { return true }
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        return file.length == 0
    }

    /// Below −60 dBFS: under the noise floor of any live microphone or of a
    /// call's far end, so only a tap that delivered zeros stays beneath it.
    static let silenceCeiling: Float = 0.001

    /// A track whose every sample stays under `silenceCeiling`. Stops at the
    /// first louder sample, so a track with sound in it costs one read. A
    /// track that cannot be read, cannot be measured, or has an implausibly
    /// huge frame count (such as a corrupted sparse CAF) is not called silent:
    /// the engine's own error is the better answer for it.
    static func holdsOnlySilence(_ url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url),
              file.length > 0,
              file.length <= Int64(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)
        else { return false }
        while file.framePosition < file.length {
            buffer.frameLength = 0
            guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0,
                  let peak = AudioLevel.peak(of: buffer), peak < silenceCeiling
            else { return false }
        }
        return true
    }

    /// One pass over mixed.m4a, speaker taken from the engine's diarization
    /// and then renamed to me/them by matching each utterance back against the
    /// source tracks. The mix already carries the start offsets, so its
    /// timestamps need no shifting.
    ///
    /// While our mic was off in Meet the mix leaves it out. What it heard
    /// then never reached the call: a word to somebody in the room, which has
    /// no place in the transcript or the summary, or one the call missed
    /// because we forgot the mute, which is lost with it — the price of the
    /// first. The far end is still on the system track, so their words stay.
    /// Only the mix: the track on disk keeps everything.
    func mixed() async throws -> [Transcript.Segment] {
        let dir = audio
        let importedSource = meta.isSingleSource
            ? meta.tracks.first.map { dir.appendingPathComponent($0.file) }
            : nil
        let micMuted = importedSource == nil ? mutedMic() : []
        if !micMuted.isEmpty {
            // The stretches themselves, in seconds of the session, so that
            // what attribution made of them can be checked against the log.
            log("the mic was off in Meet for \(micMuted.count) stretch(es), "
                + "\(Int(micMuted.reduce(0) { $0 + $1.upperBound - $1.lowerBound })) s in all: "
                + micMuted.map { String(format: "%.1f–%.1f", $0.lowerBound, $0.upperBound) }
                    .joined(separator: ", "))
        }
        // A settled session's archive is the mix as it stands, unless the
        // mic has to be left out of some of it.
        let sharedArchive = sharedArchive && micMuted.isEmpty
        let mixed = importedSource ?? (sharedArchive
            ? dir.appendingPathComponent(meta.tracks[0].file)
            : dir.appendingPathComponent(Self.mixedFile))
        if importedSource == nil, !sharedArchive,
           !FileManager.default.fileExists(atPath: mixed.path) {
            log("mixing tracks → \(Self.mixedFile)"
                + (micMuted.isEmpty ? "" : ", the mic left out while it was off"))
            try await AudioMixer.mix(
                meta.tracks.map {
                    AudioMixer.Track(
                        url: dir.appendingPathComponent($0.file),
                        offset: TimeInterval($0.offsetMs) / 1000,
                        channel: $0.channel,
                        silenced: $0.speaker == "me" ? micMuted : []
                    )
                },
                to: mixed
            )
        }

        log("transcribing \(Self.mixedFile) (\(engine.name))")
        let segments = try await engine.transcribe(mixed)

        let names = meta.track(for: "me").flatMap { mic in
            meta.track(for: "them").flatMap { system in
                SpeakerAttribution.resolve(
                    segments: segments,
                    mic: dir.appendingPathComponent(mic.file),
                    micOffset: TimeInterval(mic.offsetMs) / 1000,
                    system: dir.appendingPathComponent(system.file),
                    systemOffset: TimeInterval(system.offsetMs) / 1000,
                    micMuted: micMuted
                )
            }
        }
        if let names {
            let counts = names.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
            log("speakers: " + counts.sorted { $0.key < $1.key }
                .map { "\($0.key) ×\($0.value)" }
                .joined(separator: ", "))
        } else {
            log("couldn't attribute speakers to tracks — keeping diarization labels")
        }

        let transcript = segments.enumerated().map { index, segment in
            Transcript.Segment(
                speaker: names?[index] ?? segment.speaker ?? "speaker",
                start_ms: Int(segment.start * 1000),
                end_ms: Int(segment.end * 1000),
                text: segment.text
            )
        }
        return await refillingCallTrackHoles(transcript)
    }

    /// When our mic was off in Meet, on the session's clock, through the end
    /// of its longest track.
    private func mutedMic() -> [Range<TimeInterval>] {
        guard meta.track(for: "me") != nil else { return [] }
        let length = meta.tracks.compactMap { track -> TimeInterval? in
            guard let file = try? AVAudioFile(forReading: audio.appendingPathComponent(track.file)) else {
                return nil
            }
            return TimeInterval(track.offsetMs) / 1000 + Double(file.length) / file.processingFormat.sampleRate
        }.max()
        return length.map { MeetSpeakers.muted(session: session, length: $0, timeline: timeline) } ?? []
    }

    /// `transcript` with each stretch the far end spoke in and it has
    /// almost no words for (`CallTrackHoles`) asked for again from the call
    /// track alone. Alone, because what the model hears first decides the
    /// language it writes: asked with the room's Russian first, the 2026.12.02
    /// monologue came back as Russian calques, and from the call track as the
    /// Polish it was. Everything on that track is the far end, so it is
    /// `them`; which of its lines the transcript lacks, and which of the far
    /// end's few words already there they stand in for, a model reading the
    /// conversation decides (`RefillJudge`). A repair: whatever goes wrong
    /// leaves the transcript as it was, and says so in the log.
    func refillingCallTrackHoles(
        _ transcript: [Transcript.Segment]
    ) async -> [Transcript.Segment] {
        // Gemini is the engine that drops speech this way; another diarizing
        // engine would be paid a second time for a loss nobody has seen it make.
        guard engine is GeminiTranscriptionEngine,
              let system = meta.track(for: "them"), meta.track(for: "me") != nil else {
            return transcript
        }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-call-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        var call = audio.appendingPathComponent(system.file)
        let offset = TimeInterval(system.offsetMs) / 1000
        let holes: [Range<TimeInterval>]
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            if let channel = system.channel {
                let extracted = scratch.appendingPathComponent("call.m4a")
                try AudioChannelExtractor.extract(channel: channel, from: call, to: extracted)
                call = extracted
            }
            holes = CallTrackHoles.find(
                in: transcript, loud: try await AudioSlicer.audibleEachSecond(in: call),
                offset: offset)
        } catch {
            log("could not check the transcript against the call track: \(error)")
            return transcript
        }
        guard !holes.isEmpty else { return transcript }
        // Checked before Gemini is paid for an answer nobody could judge.
        guard !MeetingEgress.backends(for: .summary).isEmpty else {
            log("the far end spoke in \(holes.count) stretches the transcript has almost nothing of; "
                + "not asked again: \(RefillJudge.Failure.noModel)")
            return transcript
        }

        // In order of start, which the judge's prompt reads it in and each
        // splice keeps.
        var result = transcript.sorted { $0.start_ms < $1.start_ms }
        for (index, hole) in holes.enumerated() {
            let stretch = "\(Transcript.clock(Int(hole.lowerBound * 1000)))–"
                + "\(Transcript.clock(Int(hole.upperBound * 1000)))"
            let excerpt = scratch.appendingPathComponent("hole-\(index).m4a")
            let found: [TranscriptSegment]
            do {
                try await AudioSlicer.excerpt(
                    call, from: hole.lowerBound - offset, to: hole.upperBound - offset, into: excerpt)
                found = try await engine.transcribe(excerpt)
            } catch {
                log("the far end spoke in \(stretch) and the transcript has almost nothing of it; "
                    + "asking the call track again failed: \(error)")
                continue
            }
            guard !GeminiTranscriptionEngine.repeatsItself(found) else {
                log("the far end spoke in \(stretch) and the transcript has almost nothing of it; "
                    + "asked the call track again, the answer repeated one phrase")
                continue
            }
            let start = Int(hole.lowerBound * 1000), end = Int(hole.upperBound * 1000)
            let answer = found.map {
                Transcript.Segment(
                    speaker: "them",
                    start_ms: start + Int($0.start * 1000),
                    end_ms: start + Int($0.end * 1000),
                    text: $0.text)
            }
            let removable = RefillJudge.removable(in: result, start: start, end: end, answer: answer)
            let verdict: RefillJudge.Verdict
            do {
                verdict = try await RefillJudge.ask(RefillJudge.prompt(
                    result, start: start, end: end, removable: removable, answer: answer))
            } catch {
                // Every model on the route failed: the next stretch would be
                // paid to Gemini and then refused the same way.
                let rest = holes.count - index - 1
                log("the far end spoke in \(stretch) and the transcript has almost nothing of it; "
                    + "asked the call track again, but nothing judged the answer, so it stays out"
                    + (rest > 0 ? ", and \(rest) more not asked" : "") + ": \(error)")
                break
            }
            let spliced = RefillJudge.splice(
                result, removable: removable, answer: answer, verdict: verdict)
            result = spliced.transcript
            log("the far end spoke in \(stretch) and the transcript has almost nothing of it; "
                + "asked the call track again: \(spliced.added) of \(answer.count) lines added, "
                + "\(spliced.dropped) replaced" + (verdict.why.map { ": \($0)" } ?? ""))
        }
        return result
    }
}

/// The slice of meta.json the coordinator needs: which files exist, who they
/// represent, and how far each track started after the earliest one.
struct SessionMeta {
    struct Track {
        let file: String
        let speaker: String
        let offsetMs: Int
        let channel: Int?
    }

    let tracks: [Track]
    /// What the session knows about the meeting. All of it goes into the
    /// summary prompt: knowing the subject, who was in the room and which app
    /// the call ran in measurably improves what comes back — not least because
    /// a summarizer given names can use them instead of "me" and "them".
    let title: String?
    let attendees: [String]
    let app: String?

    var isSingleSource: Bool {
        tracks.count == 1 && tracks[0].speaker == "speaker"
    }

    func track(for speaker: String) -> Track? {
        tracks.first { $0.speaker == speaker }
    }

    enum MetaError: Error, CustomStringConvertible {
        case unreadable(URL)

        var description: String {
            switch self {
            case .unreadable(let url): return "can't parse \(url.path)"
            }
        }
    }

    static func read(from dir: URL) throws -> SessionMeta {
        let url = dir.appendingPathComponent("meta.json")
        guard
            let data = try? Data(contentsOf: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let files = json["files"] as? [String: String]
        else { throw MetaError.unreadable(url) }

        // Sessions recorded before offsets were captured default to 0 —
        // tracks start within tens of milliseconds of each other anyway.
        let offsets = json["start_offset_ms"] as? [String: Int] ?? [:]
        let channels = json["audio_channels"] as? [String: Int] ?? [:]
        var tracks: [Track] = []
        if let mic = files["mic"] {
            tracks.append(Track(
                file: mic,
                speaker: "me",
                offsetMs: offsets["mic"] ?? 0,
                channel: channels["mic"]))
        }
        if let system = files["system"] {
            tracks.append(Track(
                file: system,
                speaker: "them",
                offsetMs: offsets["system"] ?? 0,
                channel: channels["system"]))
        }
        if let source = files["source"] {
            tracks.append(Track(
                file: source,
                speaker: "speaker",
                offsetMs: offsets["source"] ?? 0,
                channel: channels["source"]))
        }
        let calendar = json["calendar"] as? [String: Any]
        return SessionMeta(
            tracks: tracks,
            title: (json["title"] as? String) ?? (calendar?["title"] as? String),
            attendees: calendar?["attendees"] as? [String] ?? [],
            app: json["app"] as? String
        )
    }
}
