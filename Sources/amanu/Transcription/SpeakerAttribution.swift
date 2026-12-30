import AVFoundation
import Foundation

/// Puts amanu's me/them back on top of a diarizing engine's anonymous labels.
///
/// The engine only ever sees the mix, so all it can say is "A" and "B". But we
/// still have the two source tracks, and they answer the question directly:
/// whoever was loud on mic.caf while an utterance was spoken *is* the person
/// who spoke it.
///
/// The comparison is made per utterance and then settled per voice, and that
/// second half is the part worth explaining. A diarization label is a voice,
/// and a voice is a person; the track it arrives on is not. The far end comes
/// out of the speakers and back into the room mic, so some minority of one
/// person's utterances always reads as louder on the mic — across every real
/// session recorded on 18 August, every single voice appeared on both tracks,
/// the minority side running from 3% to 38% of that voice's utterances.
/// Deciding the side utterance by utterance therefore turned every person into
/// two speakers, and `2026.08.18-1024` shows the bill: the naming pass looked
/// at "me A" and at "them", identified each of them as Миша, at high
/// confidence, with a different quote apiece — and was right both times,
/// because they were both Миша. So the side is a majority verdict over the
/// whole meeting, and a voice keeps one name from beginning to end.
///
/// Except where a voice is not one person. The engine sometimes puts people
/// from both sides under one label, and the verdict then carries whoever lost
/// it to the wrong side: on 7 October 2026 (`2026.10.07-1501`) the far end's
/// answer to a question came back as ours, and our backchannels around it as
/// theirs. A voice that leaks is on both tracks, so an utterance only one
/// track carried keeps that track's side.
///
/// The labels still earn their keep on the far side: three people sharing one
/// room mic are all "them", and only diarization can tell them apart. So the
/// name is side + label, with the label dropped when a side has only one.
///
/// Levels aren't comparable raw — the mic runs at whatever gain the device
/// picked, the system tap at playback level — so each envelope is normalized
/// against its own loud-speech level before the comparison.
enum SpeakerAttribution {
    /// Resolution of the envelope in seconds. Speech energy at 100 ms is
    /// stable enough to attribute and cheap enough to compute for a long
    /// meeting in one pass.
    private static let bucket: TimeInterval = 0.1

    /// Absolute RMS floor, about −46 dBFS: below this a bucket is room tone,
    /// fan noise or a hot preamp, not somebody talking.
    ///
    /// Normalizing each track against its own p90 is what makes two different
    /// gains comparable — and it's also why this floor has to exist. A track
    /// that carries no speech at all still gets normalized against its own
    /// noise, so its noise comes out at the same relative level as the other
    /// track's speech and can win the comparison outright. Measured on a real
    /// one-sided session (2026.08.17): the far end spoke on the system track
    /// at −22 dB mean, the mic held nothing but room noise at −62 dB, and
    /// every utterance was credited to "me". A floor in absolute terms is the
    /// only thing that separates the two cases, because after normalization
    /// they look identical.
    private static let speechFloor: Float = 0.005

    /// How much louder than the far end's echo a mic bucket has to be to count
    /// as us: 3×, about 9.5 dB. The coupling it multiplies is the quietest
    /// tenth of the call's echo, and the echo in one bucket swings well clear
    /// of that — the room rings, the delay straddles a bucket, somebody turns
    /// the speakers up. Replayed in October 2026 over 21 real recordings,
    /// every margin from 1.5× to 6× put all three echoed far ends named in
    /// `resolve` back on their side and moved no other voice, 1.5× by a single
    /// utterance. It also sets how far over the echo we have to speak to be
    /// heard through it, which on those three calls came to at least 11 to
    /// 13 dB over a typical bucket of echo, and is why it is the middle of
    /// that range and not its top.
    private static let echoMargin: Float = 3

    /// How far behind the system track its echo reaches the mic, in buckets.
    /// Measured by cross-correlating the two, through the MacBook's own
    /// speakers: 25 ms on a FaceTime call; 145–160 ms in the browser, drifting
    /// to 250 ms over half an hour (2026.10.07-1600) and lying at 400–420 ms
    /// through the second half of 2026.09.30-1602.
    private static let echoReach = 5

    /// How many buckets have to follow a whole reach of the system track
    /// above the speech floor, speech or line noise alike, to say how loud its
    /// echo runs: five seconds' worth. Fewer leave the mic as it was recorded.
    private static let echoSample = 50

    /// How far into a mute an utterance has to start to be the far end's
    /// for lying wholly inside it. The last word before the mic went off can
    /// be timed late into the mute — the report of the mute lands up to a
    /// scan after the click, and the engine's times run a few tenths to a
    /// second out — and would go to the far end. One that starts sooner
    /// goes where its voice went: the tracks cannot tell, as the mix held
    /// no mic there, and the far end answering over our "ok" would take it.
    /// The price is a short line of the far end's under our voice in a mute's
    /// first moments, which comes to us. Chosen in December 2026 to match
    /// `MeetSpeakers.unmuting`, unmeasured on real calls, and due to be
    /// weighed against them.
    static let muting: TimeInterval = 1.5

    /// How far into a mute our last word before it can still end. One that
    /// starts within `muting` and runs on past this is no last word but the
    /// far end answering at once, which the engine can file under our voice
    /// (2026.10.07-1501), and left to its voice a whole answer of theirs
    /// would come to us. As much a guess as `muting`, and twice it.
    static let lastWord: TimeInterval = 2 * muting

    private enum Side {
        case me, them
        var name: String { self == .me ? "me" : "them" }
    }

    /// Speaker names for `segments`, in order. Returns nil when the source
    /// tracks can't settle it — the caller should then keep the engine's raw
    /// labels rather than inventing an answer.
    ///
    /// `micOffset` / `systemOffset` are the tracks' start offsets on the mixed
    /// clock: a segment at mixed time T sits at T − offset inside its track.
    ///
    /// `micMuted`, on the mixed clock, is where the mix left the mic out
    /// because it was muted in the call. Whatever the engine heard there came
    /// in through the system track, so the mic reads as silent there: an echo
    /// or a vacuum cleaner on it (2026.10.05-0905) cannot take the far end's
    /// words. Its level and whether it recorded anything at all are still
    /// taken from the whole track, so the mute moves nothing outside itself.
    static func resolve(
        segments: [TranscriptSegment],
        mic: URL,
        micOffset: TimeInterval,
        system: URL,
        systemOffset: TimeInterval,
        micMuted: [Range<TimeInterval>] = []
    ) -> [String]? {
        let sharedArchive = mic.standardizedFileURL == system.standardizedFileURL
        guard !segments.isEmpty,
              let micEnvelope = Envelope(url: mic, channel: sharedArchive ? 0 : nil),
              let systemEnvelope = Envelope(url: system, channel: sharedArchive ? 1 : nil),
              // A silent mic still answers: the mix is only ever the two
              // tracks, so whatever the engine heard came in through the
              // system one. A silent system track does not. It is what a tap
              // without its permission records (rca-002), and what an
              // in-person meeting records too, so it cannot say whose voices
              // the mic heard.
              !systemEnvelope.isSilent
        else { return nil }

        // On the speakers the mic hears the far end as well as us, and where
        // that echo is louder on the mic than we are, or we said little, the
        // mic's p90 is the echo itself. Normalizing then cancels exactly the
        // level the echo lost on its way, so every far-end utterance reads
        // the same on both tracks and is a coin toss, and the vote below puts
        // the whole voice on whichever side the coins favoured. A FaceTime
        // call on the MacBook's speakers (2026.10.07-1540) came out with the
        // far end as "me A", by 11 utterances to 7; a call recorded with
        // nobody at the Mac (2026.10.07-1600) put five far-end voices on our
        // side, and a browser call on the same speakers (2026.09.30-1602) one.
        // So the mic is read for what it heard over the echo: a bucket the far
        // end could account for is not us.
        //
        // The mic as recorded still answers whether it heard anything at all.
        let muted = micMuted.map { ($0.lowerBound - micOffset)..<($0.upperBound - micOffset) }
        let ours = micEnvelope.withoutEcho(
            of: systemEnvelope, shift: Int(((micOffset - systemOffset) / bucket).rounded()))
            .silenced(muted)
        // The mic as the mix carried it.
        let mixedMic = micEnvelope.silenced(muted)

        // First pass: whichever track is louder over the utterance spoke it.
        //
        // An utterance the far end said nothing over is ours, however little
        // of it reached the mic: the mix is only ever the two tracks, so the
        // engine heard it through the mic. Before `MicRecorder.rawGain`, a
        // FaceTime call heard us at −54 to −62 dBFS, under the floor, and a
        // lower floor would not have helped — the far end, coming back out of
        // the speakers, read louder there than we did (2026.10.01-1323). Only
        // a mic that recorded nothing leaves such an utterance undecided.
        //
        // An utterance wholly inside a mute is the far end's, however the
        // tracks read: the mix carried nothing else there. Unless it starts in
        // the mute's first `muting` and ends by `lastWord`, where it may be our
        // last word timed late, and is left to its voice.
        let early = segments.map { segment in
            micMuted.contains {
                $0.lowerBound <= segment.start && segment.start < $0.lowerBound + muting
                    && segment.end <= min($0.upperBound, $0.lowerBound + lastWord)
            }
        }
        let inside = segments.indices.map { index in
            !early[index] && micMuted.contains {
                $0.lowerBound <= segments[index].start && segments[index].end <= $0.upperBound
            }
        }
        var sides: [Side?] = segments.indices.map { index in
            let segment = segments[index]
            guard segment.end > segment.start, !early[index] else { return nil }
            if inside[index] { return .them }
            let me = ours.level(
                from: segment.start - micOffset, to: segment.end - micOffset)
            let them = systemEnvelope.level(
                from: segment.start - systemOffset, to: segment.end - systemOffset)
            guard them > 0 else { return micEnvelope.isSilent ? nil : .me }
            return me > them ? .me : .them
        }
        guard sides.contains(where: { $0 != nil }) else { return nil }

        // Second pass: count where each voice landed, and put the whole voice
        // on the side that won. Nobody changes tracks halfway through a
        // meeting; the minority readings are the room mic hearing the far end
        // through the speakers.
        //
        // A reading of "them" votes only where the far end's track held
        // speech for at least half the utterance. The far end's own voice
        // fills the utterances it speaks; one it spoke over only part of is
        // as likely to be us, with the far end answering over us — and when
        // the mic hears us under the floor, the far end is all it reads as.
        // With the rule above alone, a call of 30 September 2026
        // (2026.09.30-1526) kept our voice by four utterances to three. The
        // voice is still counted in, so one heard only that way stays on the
        // far side.
        var majority: [String: (me: Int, them: Int)] = [:]
        for (segment, side) in zip(segments, sides) {
            guard let side, let label = segment.speaker else { continue }
            var tally = majority[label] ?? (0, 0)
            if side == .me {
                tally.me += 1
            } else if systemEnvelope.share(
                from: segment.start - systemOffset, to: segment.end - systemOffset) >= 0.5 {
                tally.them += 1
            }
            majority[label] = tally
        }
        let settled = majority.mapValues { $0.me > $0.them ? Side.me : Side.them }

        // An utterance read against its voice's verdict, over which only the
        // track it read on carried speech — that track for at least half of
        // it, the other for a tenth at most — did not leak: the engine put
        // someone under the wrong label. It keeps its own reading and loses
        // the label, to take its side's plain name, the one naming gives the
        // owner on ours. Kept, the label would be one more voice on that side
        // for a backchannel, and where the side had only one, every name on
        // it would take a letter, ours included.
        //
        // Both tracks count as the mix carried them, not the mic as the first
        // pass reads it. Over the far end's words their echo puts an
        // utterance on both tracks, for the vote to settle. In the moment
        // after them only the echo rings on, and the mic carries an utterance
        // there alone: a backchannel of ours in it stays ours, where the mic
        // read over the echo would hold too little of us to keep it from the
        // far end's voice.
        //
        // No minimum length, though a tenth of a second is a bucket or two
        // and the engine's timestamps on a backchannel are a guess. The
        // backchannels in `2026.10.07-1501` were that short, and their
        // guesses fell on the track that carried them. A guess a few tenths
        // off can fall where only the other side's track carried anything,
        // and now goes to that side: one of ours did in `2026.10.01-1103`,
        // over the far end's speech, and one would over a far end's line
        // humming above the floor; a word of theirs timed onto its own echo
        // would come to us. The verdict used to mend that.
        let voices = zip(segments, sides).enumerated().map { index, pair -> String? in
            let (segment, side) = pair
            guard let side, let label = segment.speaker, settled[label] != side else {
                return segment.speaker
            }
            // Nor did one wholly inside a mute: the far end is all the mix
            // carried there.
            if inside[index] { return nil }
            let mic = mixedMic.share(
                from: segment.start - micOffset, to: segment.end - micOffset)
            let system = systemEnvelope.share(
                from: segment.start - systemOffset, to: segment.end - systemOffset)
            let (own, other) = side == .me ? (mic, system) : (system, mic)
            return own >= 0.5 && other <= 0.1 ? nil : label
        }

        // Utterances with no voice — none from the engine, or none left after
        // the above — have nothing to be settled with, so they keep their own
        // reading — or, where neither track could have carried it, the side
        // that spoke last. That is a dropout, not a new speaker.
        //
        // One left to its voice in a mute's first moments, whose voice
        // settled nowhere else, is the far end's. It is no dropout: the engine
        // heard a voice there, and not the one of ours that spoke before it.
        // Our own last word is lost to them only where it was all we said in
        // that piece of the call.
        var previous: Side = .them
        for i in sides.indices {
            if let label = voices[i], let side = settled[label] {
                sides[i] = side
                previous = side
            } else if let side = sides[i] ?? (early[i] ? .them : nil) {
                sides[i] = side
                previous = side
            } else {
                sides[i] = previous
            }
        }

        // Name each side. The label only survives where a side actually holds
        // more than one person — otherwise "them" beats "them A".
        var labelsPerSide: [String: Set<String>] = [:]
        for (voice, side) in zip(voices, sides) {
            guard let side, let label = voice else { continue }
            labelsPerSide[side.name, default: []].insert(label)
        }
        // Sorted so the suffixes are stable across reruns rather than
        // whatever order the set iterates in.
        let suffixes = labelsPerSide.mapValues { labels -> [String: String] in
            let sorted = labels.sorted()
            guard sorted.count > 1 else { return [:] }
            return Dictionary(uniqueKeysWithValues: sorted.enumerated().map {
                ($0.element, Self.suffix($0.offset))
            })
        }

        return zip(voices, sides).map { voice, side in
            let name = (side ?? .them).name
            guard let label = voice,
                  let suffix = suffixes[name]?[label]
            else { return name }
            return "\(name) \(suffix)"
        }
    }

    /// A, B, … Z, then fall back to numbers rather than wrapping. Shared with
    /// `DiarizationAlignment` so local and cloud diarization emit matching labels.
    static func suffix(_ index: Int) -> String {
        index < 26
            ? String(UnicodeScalar(UInt8(65 + index)))
            : String(index + 1)
    }

    /// A track's loudness over time, in fixed-width buckets, normalized so it
    /// can be compared against another track recorded at a different gain.
    private struct Envelope {
        private var buckets: [Float]
        private let reference: Float
        /// Digital zero nine tenths of the time and never loud enough to be
        /// speech the rest of it: nothing anyone said reached this track.
        /// Only the tracks as recorded can say so. In `audio.m4a` the
        /// encoder's own noise stands in for the zeros, so a transcription
        /// from the archive reads a dead track as a merely quiet one.
        let isSilent: Bool

        /// Read the file once, streaming, and reduce it to per-bucket RMS.
        /// nil if the file is missing or empty.
        init?(url: URL, channel selectedChannel: Int? = nil) {
            guard
                FileManager.default.fileExists(atPath: url.path),
                let file = try? AVAudioFile(forReading: url),
                file.length > 0
            else { return nil }

            let format = file.processingFormat
            if let selectedChannel, selectedChannel >= Int(format.channelCount) { return nil }
            let framesPerBucket = max(1, Int(format.sampleRate * SpeakerAttribution.bucket))
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(framesPerBucket * 10)
            ) else { return nil }

            var out: [Float] = []
            var carrySquares: Float = 0
            var carryFrames = 0

            while true {
                buffer.frameLength = 0
                guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 else { break }
                guard let channels = buffer.floatChannelData else { break }
                let channelCount = Int(format.channelCount)
                let frames = Int(buffer.frameLength)

                for frame in 0..<frames {
                    let sample: Float
                    if let selectedChannel {
                        sample = channels[selectedChannel][frame]
                    } else {
                        var mixed: Float = 0
                        for channel in 0..<channelCount {
                            mixed += channels[channel][frame]
                        }
                        sample = mixed / Float(channelCount)
                    }
                    carrySquares += sample * sample
                    carryFrames += 1
                    if carryFrames == framesPerBucket {
                        out.append((carrySquares / Float(framesPerBucket)).squareRoot())
                        carrySquares = 0
                        carryFrames = 0
                    }
                }
            }
            if carryFrames > 0 {
                out.append((carrySquares / Float(carryFrames)).squareRoot())
            }
            guard !out.isEmpty else { return nil }

            // Normalize against the track's own loud-speech level, not its
            // peak: a single door slam shouldn't rescale a whole meeting.
            //
            // A track that is digital zero nine tenths of the time has no
            // such level at its 90th percentile — a far end that said one
            // thing all meeting, a mic that went dead on a route change — so
            // it is taken from the stretches that held speech. A track with
            // none has no level at all, and loses every comparison anyway:
            // no bucket of it clears the floor.
            let p90 = Self.p90(of: out) ?? 0
            let speech = out.filter { $0 >= SpeakerAttribution.speechFloor }
            buckets = out
            isSilent = p90 == 0 && speech.isEmpty
            reference = p90 > 0 ? p90 : Self.p90(of: speech) ?? 1
        }

        private static func p90(of levels: [Float]) -> Float? {
            guard !levels.isEmpty else { return nil }
            let sorted = levels.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
        }

        /// Mean normalized loudness over a time range, in seconds. Ranges that
        /// fall outside the track (it started later, or ended earlier) read as
        /// silence, which is exactly right — nothing of this speaker is there.
        func level(from start: TimeInterval, to end: TimeInterval) -> Double {
            guard let span = span(from: start, to: end) else { return 0 }
            var sum: Double = 0
            // Buckets under the absolute floor contribute nothing: a track
            // with only room noise under this utterance must lose to one with
            // speech, however the two normalize.
            for i in span where buckets[i] >= SpeakerAttribution.speechFloor {
                sum += Double(buckets[i])
            }
            return sum / Double(span.count) / Double(reference)
        }

        /// This track with every bucket the far end's echo could account for
        /// dropped to silence. `shift` is the number of buckets to add to an
        /// index here for the same moment on `system`.
        ///
        /// The reference stays the one the track was recorded with. Taken
        /// again from what is left, it can fall to the room's noise, and the
        /// few buckets of echo that slip through then read as loud speech.
        func withoutEcho(of system: Envelope, shift: Int) -> Envelope {
            // How loud the far end comes back here. On the speakers, a bucket
            // after a whole reach of the system track above the speech floor
            // holds at least the echo of what the speakers played of it, and
            // whatever else is in it, us or the room, only adds; on headphones
            // it holds no echo, and among enough of them we are quiet now and
            // then. So the echo is the bottom of this track over the quietest
            // the system was in that stretch: its tenth percentile. Over the
            // quietest, not the system's same moment: what this bucket echoes
            // is up to a reach old, and a far end loud again by the syllable
            // before its echo is back would read, against that moment, as an
            // echo several times weaker than it is. How much the far end said
            // or how loud it once got cannot move that bottom, nor can line
            // noise the speakers play back as well as speech. Noise they play
            // back worse, down to a low hum they cannot play at all, drags it
            // toward how little of that noise comes back, and the gate with
            // it, as a stretch of the call on headphones does.
            // A median over its loud stretches would take us, presenting over
            // a far end listening through a noisy open mic, for the echo of
            // that noise.
            var ratios: [Float] = []
            for (i, level) in buckets.enumerated() {
                let j = i + shift
                guard j >= SpeakerAttribution.echoReach, j < system.buckets.count,
                      let quietest = system.buckets[(j - SpeakerAttribution.echoReach)...j].min(),
                      quietest >= SpeakerAttribution.speechFloor
                else { continue }
                ratios.append(level / quietest)
            }
            guard ratios.count >= SpeakerAttribution.echoSample else { return self }
            let coupling = ratios.sorted()[ratios.count / 10]

            var gated = self
            for i in buckets.indices {
                let j = i + shift
                let first = max(0, j - SpeakerAttribution.echoReach)
                let last = min(system.buckets.count - 1, j)
                guard first <= last else { continue }
                let echo = coupling * (system.buckets[first...last].max() ?? 0)
                if buckets[i] < SpeakerAttribution.echoMargin * echo {
                    gated.buckets[i] = 0
                }
            }
            return gated
        }

        /// This track read as silence over `stretches`, in seconds on its own
        /// clock, keeping the reference and `isSilent` it was recorded with.
        func silenced(_ stretches: [Range<TimeInterval>]) -> Envelope {
            var quiet = self
            for stretch in stretches {
                let first = max(0, Int(stretch.lowerBound / SpeakerAttribution.bucket))
                let last = min(buckets.count, Int((stretch.upperBound / SpeakerAttribution.bucket).rounded(.up)))
                if first < last {
                    quiet.buckets.replaceSubrange(first..<last, with: repeatElement(0, count: last - first))
                }
            }
            return quiet
        }

        /// How much of a time range held speech, from 0 to 1.
        func share(from start: TimeInterval, to end: TimeInterval) -> Double {
            guard let span = span(from: start, to: end) else { return 0 }
            let speech = span.filter { buckets[$0] >= SpeakerAttribution.speechFloor }
            return Double(speech.count) / Double(span.count)
        }

        private func span(from start: TimeInterval, to end: TimeInterval) -> ClosedRange<Int>? {
            let first = max(0, Int(start / SpeakerAttribution.bucket))
            let last = min(buckets.count - 1, Int(end / SpeakerAttribution.bucket))
            return first <= last ? first...last : nil
        }
    }
}
