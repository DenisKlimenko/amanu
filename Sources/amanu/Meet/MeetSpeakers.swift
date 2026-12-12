import Foundation

/// Names for the far end of a Google Meet call, taken from Meet itself.
///
/// Diarization can say that two voices differ and the naming pass can guess
/// who someone is from what they said, but Meet knows: it lights up the tile
/// of whoever is talking, and the tile carries the participant's name. The
/// browser extension in `Extensions/meet` writes down which tiles were lit and
/// when, through `amanu meet host`, into `directory`. This matches that
/// timeline against a finished transcript by the wall clock.
///
/// Only the far side is decided here. The mic track already says which words
/// are ours, and it says so from the audio itself; Meet's indicator is a
/// second opinion about the same thing, not a better one.
enum MeetSpeakers {
    /// One state of the call: who Meet showed as speaking from `t` on, until
    /// the next state of the same call. The extension repeats the current
    /// state every few seconds, so a gap longer than `stale` means it stopped
    /// reporting — a closed tab, a crashed browser — rather than that someone
    /// kept talking.
    struct Event: Decodable {
        struct Speaker: Decodable {
            let id: String
            let name: String?
            /// The extension's guess that this tile is ours. Our words are
            /// already known from the mic track, so our tile is only noise here.
            let `self`: Bool?
        }

        let t: Int
        /// The call this state belongs to: the meeting code from the tab's
        /// address. One connection relays every Meet tab the browser has open.
        let meeting: String?
        /// The tab that reported it: an id the extension makes once for each
        /// page load. Two tabs can be on one call — the page Meet shows
        /// before joining can stay open beside the call it led to — and each
        /// keeps reporting a state of its own. Absent from reports made
        /// before the extension sent it, which all count as one tab.
        let tab: String?
        /// The tab's title, which is `Meet - ` and the meeting's title once
        /// Meet knows it — see `title(fromTab:code:)`. Absent from reports
        /// made before the extension sent it.
        let title: String?
        let speaking: [Speaker]
        /// Whether our own mic was off in Meet. Absent when it was on, and
        /// from reports made before the extension sent it.
        let muted: Bool?

        private enum CodingKeys: String, CodingKey { case t, meeting, tab, title, speaking, muted }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            t = try container.decode(Int.self, forKey: .t)
            meeting = try container.decodeIfPresent(String.self, forKey: .meeting)
            tab = try container.decodeIfPresent(String.self, forKey: .tab)
            title = try container.decodeIfPresent(String.self, forKey: .title)
            // A "left the call" message carries no speakers at all, which is
            // exactly what it means.
            speaking = try container.decodeIfPresent([Speaker].self, forKey: .speaking) ?? []
            muted = try container.decodeIfPresent(Bool.self, forKey: .muted)
        }
    }

    /// A stretch of one participant's tile being lit, in epoch milliseconds.
    struct Turn: Equatable {
        let id: String
        let name: String?
        let startMs: Int
        let endMs: Int
    }

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/amanu/meet", isDirectory: true)

    /// Longer than the extension's heartbeat with room to spare.
    static let stale = 8_000

    /// How much of the end of a stretch with the mic off is not believed: the
    /// report that it came back on comes up to a scan late, and the
    /// recording's clock and Meet's part as a call goes on — the transcript's
    /// by 0.3 s over 2026.10.07-1600. A word said as the mic came on is the
    /// call's, and stays in the mix.
    static let unmuting = 1_500

    // MARK: - the timeline

    /// Turns from one connection's events, in the order they were written.
    ///
    /// A state lasts until the next state from the same tab on the same call,
    /// not from any other tab or call: one connection carries every Meet tab
    /// the browser has open, and a tab waiting in its lobby keeps reporting
    /// nobody speaking, which would otherwise end the turn of whoever is
    /// talking in a call in another tab at each of its reports. That lobby can
    /// be this very call's — the page Meet shows before joining, left open
    /// beside it — so the call's code alone does not tell whose state a report
    /// is. Reports that name no call, or no tab, all belong to one, and follow
    /// one another as they always did.
    static func turns(from events: [Event]) -> [Turn] {
        states(events).flatMap { event, end in
            event.speaking.filter { $0.`self` != true }.map {
                Turn(id: $0.id, name: $0.name, startMs: event.t, endMs: end)
            }
        }
    }

    /// When our mic was off in Meet, in epoch milliseconds, from events in the
    /// order they happened, between two moments. A state ends as it does for
    /// `turns(from:)`. Only a call somebody else spoke in then counts: a tab
    /// left alone in a call, muted, says nothing about what is being recorded.
    /// And only while no tab in that call has the mic on: a second tab of
    /// the same call, as Meet's companion mode or a tab joined to present
    /// opens, sits muted while we talk in the first. A tab is in the call
    /// from its first report that shows it there, a tile speaking or a mute:
    /// the page Meet shows before joining reports its call too, every few
    /// seconds and with no mic state, and would otherwise cancel every mute.
    static func muted(from events: [Event], between startMs: Int, and endMs: Int) -> [Range<Int>] {
        let all = states(events)
        let reported = all.filter { $0.end > startMs && $0.event.t < endMs }
        let calls = Set(reported.filter { $0.event.speaking.contains { $0.`self` != true } }
            .map(\.event.meeting))
        var joined: [String: Int] = [:]
        for state in all where !state.event.speaking.isEmpty || state.event.muted == true {
            let key = "\(state.event.meeting ?? "") \(state.event.tab ?? "")"
            if joined[key] == nil { joined[key] = state.event.t }
        }
        let on = reported.filter { state in
            guard state.event.muted != true,
                  let since = joined["\(state.event.meeting ?? "") \(state.event.tab ?? "")"] else { return false }
            return state.event.t >= since
        }
        return reported.filter { $0.event.muted == true && calls.contains($0.event.meeting) }
            .flatMap { off in
                on.filter { $0.event.meeting == off.event.meeting && $0.event.t < off.end && $0.end > off.event.t }
                    .reduce([off.event.t..<off.end]) { left, on in
                        left.flatMap { range in
                            [range.lowerBound..<min(range.upperBound, max(range.lowerBound, on.event.t)),
                             max(range.lowerBound, min(range.upperBound, on.end))..<range.upperBound]
                                .filter { !$0.isEmpty }
                        }
                    }
            }
    }

    /// Each event with the moment its state ends, as `turns(from:)` explains.
    private static func states(_ events: [Event]) -> [(event: Event, end: Int)] {
        events.indices.compactMap { index in
            let event = events[index]
            let next = events[(index + 1)...]
                .first { $0.meeting == event.meeting && $0.tab == event.tab }?.t
                ?? event.t + stale
            let end = min(next, event.t + stale)
            return end > event.t ? (event, end) : nil
        }
    }

    /// Every turn recorded between two moments, across however many
    /// connections the browser made — one per browser profile, carrying all
    /// its Meet tabs, and a new one each time the extension's worker was
    /// restarted.
    static func turns(in dir: URL = directory, from startMs: Int, to endMs: Int) -> [Turn] {
        connections(in: dir, from: startMs, to: endMs).flatMap {
            Self.turns(from: $0).filter { $0.endMs > startMs && $0.startMs < endMs }
        }
    }

    /// Every stretch our mic was off in Meet between two moments, each less
    /// its last `unmuting`.
    ///
    /// Unlike a turn, a state here is ended by its tab's next report on any
    /// connection. The worker restarting mid-call opens a new one, and the old
    /// one's last report would otherwise keep the mic off for up to `stale`
    /// after it came back on. Reports of the mute all name their tab, so two
    /// browsers cannot end each other's.
    static func muted(in dir: URL = directory, from startMs: Int, to endMs: Int) -> [Range<Int>] {
        let events = connections(in: dir, from: startMs, to: endMs).joined().sorted { $0.t < $1.t }
        // Read on past the end, so that a mute still on when the recording
        // ends is cut short where it ended rather than where the recording did.
        let reported = Self.muted(from: events, between: startMs, and: endMs + stale)
            .sorted { $0.lowerBound < $1.lowerBound }
        var stretches: [Range<Int>] = []
        for range in reported {
            if let last = stretches.last, range.lowerBound <= last.upperBound {
                stretches[stretches.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                stretches.append(range)
            }
        }
        return stretches.compactMap {
            $0.upperBound - unmuting > $0.lowerBound ? $0.lowerBound..<($0.upperBound - unmuting) : nil
        }
    }

    /// A Meet call this Mac is in: its meeting code, and the title Meet shows
    /// for it when it shows one.
    struct Call: Hashable {
        let code: String
        let title: String?
    }

    /// The Meet calls this Mac is in at `now`, most recently reported first:
    /// those the extension has reported within `stale`, from the call or from
    /// its waiting room. A recording starting now uses them to find its own
    /// calendar event among everyone else's, and Meet's title where the
    /// calendar has none.
    ///
    /// A call left less than `stale` ago still counts, because the extension's
    /// goodbye looks like a quiet heartbeat. If two calls back to back ever get
    /// mixed up, the message needs a "left" of its own.
    static func callsInProgress(in dir: URL = directory, at now: Date) -> [Call] {
        let nowMs = Int(now.timeIntervalSince1970 * 1000)
        let recent = connections(in: dir, from: nowMs - stale, to: nowMs).joined()
            .filter { $0.t > nowMs - stale && $0.t <= nowMs }
            .sorted { $0.t > $1.t }
        var calls: [Call] = []
        for event in recent {
            guard let code = event.meeting?.lowercased(), !code.isEmpty,
                  !calls.contains(where: { $0.code == code })
            else { continue }
            calls.append(Call(code: code, title: title(fromTab: event.title, code: code)))
        }
        return calls
    }

    /// The meeting's title from the tab's, which Meet writes as `Meet - ` and
    /// the title (seen during a call on 1 October 2026). Nothing else counts
    /// as a title. A tab showing only the meeting code, or just `Meet`, says
    /// nothing the code does not, and a wrong name is worse than the app's.
    /// Whether Meet writes the prefix the same way in every language is not
    /// known — `docs/pitfalls.md`.
    static func title(fromTab tab: String?, code: String) -> String? {
        let prefix = "Meet - "
        guard let tab, tab.hasPrefix(prefix) else { return nil }
        let title = tab.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return title.isEmpty || title.lowercased() == code.lowercased() ? nil : title
    }

    /// The events of every connection that can hold something between two
    /// moments, one list per connection, in the order they were written.
    private static func connections(in dir: URL, from startMs: Int, to endMs: Int) -> [[Event]] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return [] }
        let decoder = JSONDecoder()
        return files.filter { $0.pathExtension == "jsonl" }.compactMap { file in
            // Named for the moment the connection opened, and last written when
            // it closed: a file outside those two moments holds none of the
            // meeting, and years of calls are not worth parsing to learn that.
            if let opened = Int(file.deletingPathExtension().lastPathComponent), opened > endMs {
                return nil
            }
            if let written = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate,
               Int(written.timeIntervalSince1970 * 1000) < startMs {
                return nil
            }
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return text.split(separator: "\n").compactMap {
                try? decoder.decode(Event.self, from: Data($0.utf8))
            }
        }
    }

    // MARK: - matching

    /// The far-end segments relabelled by the Meet participant who was
    /// speaking, and the name behind each new label. nil when the timeline has
    /// nothing to say about this transcript, which leaves it exactly as the
    /// engine and the track attribution left it.
    ///
    /// Two sources of evidence, in order:
    ///
    /// 1. **The segment's own time.** A participant whose tile was lit for at
    ///    least 30% of the utterance, and for at least twice as long as anyone
    ///    else's, spoke it. Most utterances are settled here.
    /// 2. **The segment's voice.** Short replies can finish before Meet's
    ///    indicator catches up, and two people talking over each other light
    ///    two tiles. When the engine's own label for a voice was matched to one
    ///    participant for at least three quarters of its settled time, its
    ///    unsettled utterances follow.
    ///
    /// Whatever is left is labelled plain `them`: somebody on the far end whom
    /// neither the timeline nor the voice could place. That keeps an honest
    /// "they said" rather than guessing a name.
    static func attribute(
        _ segments: [Transcript.Segment],
        turns: [Turn],
        originMs: Int
    ) -> (segments: [Transcript.Segment], names: [String: String])? {
        let theirs = segments.indices.filter { isFarEnd(segments[$0].speaker) }
        guard !theirs.isEmpty, !turns.isEmpty else { return nil }

        var direct: [Int: String] = [:]
        for index in theirs {
            direct[index] = dominant(segments[index], turns: turns, originMs: originMs)
        }

        var votes: [String: [String: Int]] = [:]
        for (index, participant) in direct {
            let segment = segments[index]
            votes[segment.speaker, default: [:]][participant, default: 0]
                += max(1, segment.end_ms - segment.start_ms)
        }
        let byVoice = votes.compactMapValues { tally -> String? in
            let total = tally.values.reduce(0, +)
            guard let top = tally.max(by: { $0.value < $1.value }),
                  top.value * 4 >= total * 3
            else { return nil }
            return top.key
        }

        let chosen = theirs.map { direct[$0] ?? byVoice[segments[$0].speaker] }
        guard chosen.contains(where: { $0 != nil }) else { return nil }

        // Letters in order of first appearance, so re-running over the same
        // meeting gives the same labels.
        var order: [String] = []
        for participant in chosen.compactMap({ $0 }) where !order.contains(participant) {
            order.append(participant)
        }
        let unplaced = chosen.contains { $0 == nil }
        let label: [String: String] = Dictionary(uniqueKeysWithValues: order.enumerated().map {
            ($0.element, order.count == 1 && !unplaced
                ? "them" : "them \(SpeakerAttribution.suffix($0.offset))")
        })

        var relabelled = segments
        for (index, participant) in zip(theirs, chosen) {
            let segment = segments[index]
            relabelled[index] = Transcript.Segment(
                speaker: participant.flatMap { label[$0] } ?? "them",
                start_ms: segment.start_ms,
                end_ms: segment.end_ms,
                text: segment.text)
        }

        // The most recent name wins: people rename themselves mid-call rarely,
        // and when they do the later name is the one they chose.
        var names: [String: String] = [:]
        for turn in turns.sorted(by: { $0.startMs < $1.startMs }) {
            if let key = label[turn.id], let name = turn.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                names[key] = name
            }
        }
        return (relabelled, names)
    }

    private static func isFarEnd(_ label: String) -> Bool {
        label == "them" || label.hasPrefix("them ")
    }

    private static func dominant(
        _ segment: Transcript.Segment,
        turns: [Turn],
        originMs: Int
    ) -> String? {
        let start = originMs + segment.start_ms
        let end = originMs + max(segment.end_ms, segment.start_ms + 1)
        var lit: [String: Int] = [:]
        for turn in turns where turn.endMs > start && turn.startMs < end {
            lit[turn.id, default: 0] += min(end, turn.endMs) - max(start, turn.startMs)
        }
        let ranked = lit.sorted { $0.value > $1.value }
        guard let top = ranked.first, top.value * 10 >= (end - start) * 3 else { return nil }
        if ranked.count > 1, ranked[1].value * 2 > top.value { return nil }
        return top.key
    }

    // MARK: - a session

    /// What the timeline makes of a session's freshly merged segments: the far
    /// end split into one label per person Meet saw speak, and their names.
    /// Nil when Meet has nothing for this call.
    ///
    /// Worked out before `transcript.json` is written, so the transcript
    /// carries the labels; `record` writes the names once it is committed,
    /// and the naming pass that follows only asks a model about whoever Meet
    /// could not place.
    static func attribution(
        of segments: [Transcript.Segment],
        session dir: URL,
        timeline: URL = directory
    ) -> (segments: [Transcript.Segment], names: [String: String])? {
        guard let origin = originMs(of: dir), let last = segments.map(\.end_ms).max() else {
            return nil
        }
        // Our own tile, when the extension could not tell it was ours: the
        // name on it is the one the naming pass would give the mic track.
        let owner = SpeakerNamer.ownerName()
        let turns = turns(in: timeline, from: origin, to: origin + last)
            .filter { $0.name == nil || $0.name != owner?.name }
        return attribute(segments, turns: turns, originMs: origin)
    }

    /// Writes what `attribution` found into speakers.json. Only once the
    /// transcript is committed: committing a new version of one leaves
    /// speakers.json with the names a person gave, and Meet's, written before,
    /// went with the rest.
    ///
    /// A name somebody gave the far end does not outlive the transcript it was
    /// given in. Meet's letters follow who speaks first in each transcript, so
    /// in a new version `them B` can be someone else, and a name kept on the
    /// letter would be put on them.
    static func record(
        _ result: (segments: [Transcript.Segment], names: [String: String]),
        session dir: URL,
        log: (String) -> Void
    ) {
        let owner = SpeakerNamer.ownerName()
        var names = SpeakerNames.read(from: dir) ?? SpeakerNames()
        names.speakers = names.speakers.filter { !isFarEnd($0.key) }
        for (label, name) in result.names {
            names.speakers[label] = SpeakerNames.Entry(name: name, source: .meet)
        }
        // The naming pass only runs over a session with no speakers.json, so
        // once this writes one the pass is done — and the name it would still
        // have added, ours, is added here. Whoever Meet could not place stays
        // a plain `them` rather than going to a model.
        if let owner, names.speakers["me"]?.source != .manual,
           result.segments.contains(where: { $0.speaker == "me" }) {
            names.speakers["me"] = owner
        }
        do {
            try names.write(to: dir)
        } catch {
            log("couldn't write Meet speaker names: \(error)")
            return
        }
        log("Meet named " + result.names.sorted { $0.key < $1.key }
            .map { "\($0.key) → \($0.value)" }.joined(separator: ", "))
    }

    /// When our mic was off in Meet during a session `length` seconds long,
    /// in seconds on the session's clock: what the mix for transcription
    /// leaves the mic out of. Nothing when the session has no origin.
    static func muted(
        session dir: URL,
        length: TimeInterval,
        timeline: URL = directory
    ) -> [Range<TimeInterval>] {
        guard let origin = originMs(of: dir) else { return [] }
        return muted(in: timeline, from: origin, to: origin + Int(length * 1000)).map {
            TimeInterval($0.lowerBound - origin) / 1000..<TimeInterval($0.upperBound - origin) / 1000
        }
    }

    /// The wall-clock moment a session's transcript counts from. Sessions
    /// recorded before `origin_ms` existed fall back to `started`, which is
    /// whole seconds and a little early — close enough for utterances that last
    /// several.
    static func originMs(of dir: URL) -> Int? {
        let meta = SessionState.read(dir) ?? [:]
        if let origin = meta["origin_ms"] as? Int { return origin }
        guard let started = (meta["started"] as? String)
            .flatMap({ ISO8601DateFormatter().date(from: $0) })
        else { return nil }
        return Int(started.timeIntervalSince1970 * 1000)
    }
}
