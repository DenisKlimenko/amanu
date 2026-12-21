// Synthesizes two-track "calls" (mic.caf + system.caf + meta.json + truth.json),
// as amanu itself writes them while recording. Speech is macOS `say`;
// noise, hum, a vacuum and speaker echo are generated here.
// Usage: synth <speech dir> <out dir> [case ...]   (see README.md)
import AVFoundation
import CryptoKit
import Foundation

let rate = 48_000.0
func amp(_ db: Double) -> Float { Float(pow(10, db / 20)) }

struct RNG { var s: UInt64
    mutating func next() -> Float {
        s &+= 0x9E3779B97F4A7C15; var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z ^= z >> 31
        return Float(Double(z >> 11) / Double(1 << 53)) * 2 - 1
    }
    mutating func pick<T>(_ xs: [T]) -> T { xs[min(xs.count - 1, Int((Double(next()) + 1) / 2 * Double(xs.count)))] }
}

func rms(_ x: [Float]) -> Float {
    let loud = x.filter { abs($0) > 1e-4 }
    guard !loud.isEmpty else { return 0 }
    return (loud.reduce(0) { $0 + $1 * $1 } / Float(loud.count)).squareRoot()
}
func scaled(_ x: [Float], toDb db: Double) -> [Float] {
    let r = rms(x); guard r > 0 else { return x }
    let g = amp(db) / r; return x.map { $0 * g }
}

// Speech -------------------------------------------------------------------
// Each clip is spoken once and kept: `say` voices change without a macOS
// update, and a clip spoken again in a changed voice would change the tracks
// the reference was made from. A voice this Mac lacks stops the run, since
// `say` would quietly read the text in the default voice instead.
let speechDir = URL(fileURLWithPath: CommandLine.arguments[1])
try! FileManager.default.createDirectory(at: speechDir, withIntermediateDirectories: true)
let installedVoices: [String] = {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-v", "?"]; p.standardOutput = pipe
    try! p.run(); p.waitUntilExit()
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    // "Rishi (English (India))  en_IN    # Hello…": the name is what comes before the locale.
    return text.split(separator: "\n").compactMap { line in
        line.range(of: #"\s+[a-z]{2,3}_[A-Z0-9]+\s+#"#, options: .regularExpression).map { String(line[..<$0.lowerBound]) }
    }
}()
func tts(_ voice: String, _ text: String) -> [Float] {
    let key = SHA256.hash(data: Data((voice + "\n" + text).utf8)).map { String(format: "%02x", $0) }.joined()
    let url = speechDir.appendingPathComponent("\(key.prefix(24)).caf")
    if !FileManager.default.fileExists(atPath: url.path) {
        guard installedVoices.contains(where: { $0 == voice || $0.hasPrefix(voice + " (") }) else {
            FileHandle.standardError.write(Data("missing voice: \(voice) — install it in System Settings → Accessibility → Spoken Content\n".utf8))
            exit(3)
        }
        let tmp = speechDir.appendingPathComponent("\(key.prefix(24)).part.caf")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", voice, "-o", tmp.path, "--data-format=LEI16@48000", text]
        try! p.run(); p.waitUntilExit()
        precondition(p.terminationStatus == 0, "say failed for \(voice)")
        try! FileManager.default.moveItem(at: tmp, to: url)
    }
    let f = try! AVAudioFile(forReading: url)
    precondition(f.processingFormat.sampleRate == rate)
    let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
    try! f.read(into: buf)
    return Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
}

// Noises -------------------------------------------------------------------
func white(_ n: Int, _ g: inout RNG) -> [Float] { (0..<n).map { _ in g.next() } }
func pink(_ n: Int, _ g: inout RNG) -> [Float] {
    var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
    return (0..<n).map { _ in
        let w = g.next()
        b0 = 0.99886 * b0 + w * 0.0555179; b1 = 0.99332 * b1 + w * 0.0750759
        b2 = 0.96900 * b2 + w * 0.1538520; b3 = 0.86650 * b3 + w * 0.3104856
        b4 = 0.55000 * b4 + w * 0.5329522; b5 = -0.7616 * b5 - w * 0.0168980
        let out = b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362; b6 = w * 0.115926
        return out
    }
}
func bandpass(_ x: [Float], fc: Double, q: Double) -> [Float] {
    let w0 = 2 * Double.pi * fc / rate, alpha = sin(w0) / (2 * q), a0 = 1 + alpha
    let b0 = Float(alpha / a0), b2 = Float(-alpha / a0)
    let a1 = Float(-2 * cos(w0) / a0), a2 = Float((1 - alpha) / a0)
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    return x.map { v in
        let y = b0 * v + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = v; y2 = y1; y1 = y; return y
    }
}
/// A line hum: 50 Hz and its harmonics under a bed of pink noise.
func lineNoise(_ n: Int, db: Double, _ g: inout RNG) -> [Float] {
    let p = scaled(pink(n, &g), toDb: db - 3)
    let hum = scaled((0..<n).map { i -> Float in
        let t = Double(i) / rate
        return Float((1...6).reduce(0.0) { $0 + sin(2 * .pi * 50 * Double($1) * t) / Double($1) })
    }, toDb: db - 3)
    return zip(p, hum).map { $0 + $1 }
}
/// A vacuum cleaner: broadband, strongest 200–1000 Hz, with a motor whine.
func vacuum(_ n: Int, db: Double, _ g: inout RNG) -> [Float] {
    let body = bandpass(pink(n, &g), fc: 450, q: 0.6)
    let air = scaled(white(n, &g), toDb: -60)
    let whine = (0..<n).map { Float(0.05 * sin(2 * .pi * 720 * Double($0) / rate)) }
    let bodyLevel = rms(body)
    var v = scaled(zip(zip(body, air).map { $0 + $1 }, whine).map { $0 + $1 * bodyLevel }, toDb: db)
    let fade = Int(0.4 * rate)
    for i in 0..<min(fade, n) { let k = Float(i) / Float(fade); v[i] *= k; v[n - 1 - i] *= k }
    return v
}
/// The far end coming back out of the speakers into the mic: late, quieter,
/// and ringing in the room.
func echo(of x: [Float], delayMs: Double, gainDb: Double) -> [Float] {
    let d = Int(delayMs / 1000 * rate), n = x.count
    var y = [Float](repeating: 0, count: n)
    for i in d..<n { y[i] = x[i - d] }
    for (ms, fb) in [(29.7, Float(0.55)), (37.1, Float(0.5)), (43.9, Float(0.45))] {
        let k = Int(ms / 1000 * rate); var c = [Float](repeating: 0, count: n)
        for i in 0..<n { c[i] = y[i] + (i >= k ? fb * c[i - k] : 0) }
        for i in 0..<n { y[i] += 0.25 * c[i] }
    }
    var lp: Float = 0
    let g = amp(gainDb)
    return y.map { lp = 0.6 * lp + 0.4 * $0; return lp * g }
}

// Cases --------------------------------------------------------------------
struct Utt { let who: String; let text: String; var gap = 0.6; var db: Double? = nil }
struct Case {
    let name: String
    let note: String
    let utts: [Utt]
    var micRoomDb = -63.0
    var systemFloorDb = -75.0
    var lineDb: Double? = nil            // steady noise on the far end's line
    var vacuum: (from: Double, db: Double)? = nil  // from this second (or, negative, this long after our last line) to the end
    var echo: (delayMs: Double, gainDb: Double)? = nil
    var echoFallsBack: Bool? = nil       // whether `process` must transcribe the raw tracks (meta.json)
    var lead = 1.0                       // seconds of both tracks' floor before the first line
}
let voices = ["me": "Daniel (English (UK))", "A": "Samantha (English (US))",
              "B": "Karen", "C": "Rishi", "D": "Moira"]

let baseCases: [Case] = [
    Case(name: "CC-control", note: "Ordinary call on headphones, quiet room, clean line.", utts: [
        Utt(who: "A", text: "Morning everyone. Let's start with the release status, since that is what blocks the rest of the agenda today."),
        Utt(who: "me", text: "Sure. The build went out yesterday evening, and so far we have seen no crash reports at all."),
        Utt(who: "B", text: "That matches what I see in the dashboard. Error rates are flat since the rollout began."),
        Utt(who: "A", text: "Good. Then the next question is the migration. Is the data team ready for Thursday?"),
        Utt(who: "me", text: "Mostly. They still need one more day to verify the historical tables, so Friday would be safer."),
        Utt(who: "B", text: "Friday works for me. I will tell the support team so they can warn the customers involved."),
        Utt(who: "A", text: "Great, Friday it is. Let's move on to hiring."),
        Utt(who: "me", text: "We have the final interviews next week, both for the platform role."),
    ], echoFallsBack: false),
    Case(name: "C0-quiet-far-end-on-humming-line",
         note: "Far end ~5 dB over a steady −40 dBFS line hum; headphones, quiet room.", utts: [
        Utt(who: "me", text: "Hi, can you hear me? I wanted to go through the budget numbers before the review."),
        Utt(who: "A", text: "Yes, I can hear you. Sorry about the noise, the air conditioning here is very loud today.", db: -35),
        Utt(who: "me", text: "No problem. So, the cloud costs went up quite a bit last month. Do you know why?"),
        Utt(who: "A", text: "Mostly the new analytics cluster. It was running at full size over the weekend, and nobody scaled it down.", db: -35),
        Utt(who: "A", text: "I already set up an alert, so it should not happen again next month.", gap: 0.8, db: -35),
        Utt(who: "me", text: "Okay, that helps. Can you put that in the notes for the review?"),
        Utt(who: "A", text: "Sure, I will write it up this afternoon and send it to you before the meeting.", db: -35),
        Utt(who: "me", text: "Perfect, thank you."),
    ], lineDb: -40),
    Case(name: "C1-listener-acks-over-hum",
         note: "We present on headphones; far end acks quietly (~5 dB) over a −40 dBFS line hum, plus one real turn.", utts: [
        Utt(who: "me", text: "So the first part of the plan is to move the reporting jobs onto the new scheduler, which gives us retries and proper alerting."),
        Utt(who: "A", text: "Sure.", gap: 0.3, db: -35),
        Utt(who: "me", text: "The second part is to split the large nightly job into several smaller ones, so a single failure does not delay everything.", gap: 0.4),
        Utt(who: "A", text: "Right.", gap: 0.3, db: -35),
        Utt(who: "me", text: "And the third part is the cost side. Smaller jobs can run on cheaper machines, and we expect noticeably less spend.", gap: 0.4),
        Utt(who: "A", text: "Okay.", gap: 0.3, db: -35),
        Utt(who: "me", text: "We would start in January with the least critical reports, and move the rest once those have run cleanly for a while.", gap: 0.4),
        Utt(who: "A", text: "Yeah, makes sense.", gap: 0.3, db: -35),
        Utt(who: "me", text: "That is the whole proposal. The risks are in the document, mostly around the shared credentials.", gap: 0.4),
        Utt(who: "A", text: "Thanks, this is clear. My only question is who owns the scheduler once it is live, because last time nobody did and the alerts just piled up.", gap: 0.8, db: -24),
        Utt(who: "me", text: "Good point. My team will own it, and I will add that to the document.", gap: 0.6),
        Utt(who: "A", text: "Great, thanks.", gap: 0.3, db: -35),
    ], lineDb: -40),
    Case(name: "C3-dense-far-end-on-speakers",
         note: "Far end talks almost without pause on laptop speakers; echo 150 ms, −14 dB, room ring; our backchannels sit in the echo tail.", utts: [
        Utt(who: "A", text: "Let me walk you through the incident from the beginning, because the timeline matters here and I want everyone to have the same picture."),
        Utt(who: "A", text: "In the middle of the night the primary database started rejecting connections, and the failover did not trigger as it should have.", gap: 0.15),
        Utt(who: "me", text: "Sure.", gap: 0.1),
        Utt(who: "A", text: "The reason it did not trigger is that the health check was pointed at the old host name, which still answered, so everything looked fine.", gap: 0.15),
        Utt(who: "A", text: "We only noticed when the queue depth alarm went off, and by then there were a huge number of messages waiting.", gap: 0.15),
        Utt(who: "me", text: "Right.", gap: 0.1),
        Utt(who: "A", text: "The on-call engineer switched over by hand about an hour later, and the backlog was cleared before sunrise.", gap: 0.15),
        Utt(who: "A", text: "No data was lost, but several customers saw delayed reports for most of the morning, and a few of them have already written to support.", gap: 0.15),
        Utt(who: "me", text: "Okay.", gap: 0.1),
        Utt(who: "A", text: "So the actions are to fix the health check, to test the failover every month, and to write to those customers today.", gap: 0.15),
        Utt(who: "me", text: "Thanks, that is very clear. I can take the customer emails, and I will send you a draft before lunch.", gap: 0.7),
        Utt(who: "A", text: "Perfect, thank you.", gap: 0.4),
    ], systemFloorDb: -60, echo: (150, -14)),
    Case(name: "C4-vacuum-on-mute",
         note: "Far end in our headphones (no echo), the built-in mic; we say one thing and go on mute; a vacuum at −39 dBFS on the mic from then to the end.", utts: [
        Utt(who: "A", text: "Okay, let's get started. First item is the support backlog, which grew again this week."),
        Utt(who: "me", text: "Quick note before we start: someone is cleaning my office, so I will stay on mute and mostly listen."),
        Utt(who: "A", text: "No problem. So, the backlog. What happened there?", gap: 1.5),
        Utt(who: "B", text: "Mostly the new partner integrations. Several of them changed their formats without telling us."),
        Utt(who: "A", text: "Do we have a list of which integrations broke? I would like to see whether it is the same partners as last month."),
        Utt(who: "B", text: "I will share it after the call. Most of them are the same, but one is new."),
        Utt(who: "A", text: "Then let's agree that we contact those partners directly this time, instead of only fixing the parsers."),
        Utt(who: "B", text: "Agreed. I can introduce you to the account managers."),
        Utt(who: "A", text: "Thank you. Second item is the hiring plan for the first quarter.", gap: 2.0),
        Utt(who: "B", text: "We have budget for a pair of analysts. The job descriptions are ready, but nobody has reviewed them yet."),
        Utt(who: "A", text: "I can review them tomorrow. Do we want both in the same team, or one in each region?"),
        Utt(who: "B", text: "One in each region, I think. The European team is the one that is really short of people."),
        Utt(who: "A", text: "Fine, let's do that. Third item, the dashboard migration. Where are we with it?"),
        Utt(who: "B", text: "Mostly done. The remaining reports depend on the new warehouse tables, which land next week."),
        Utt(who: "A", text: "So realistically we finish in January."),
        Utt(who: "B", text: "Yes, mid January if nothing else slips."),
        Utt(who: "A", text: "Okay, thanks everyone. Let's stop here and pick the rest up on Thursday."),
    ], vacuum: (from: -1.0, db: -39), echoFallsBack: false),
    Case(name: "C7-we-talk-most-far-end-on-humming-line",
         note: "We talk ~75% on headphones; far end mostly listens over a −40 dBFS line hum and answers briefly at normal level.", utts: [
        Utt(who: "me", text: "Let me give you the background first. We have been running the pricing experiment in several markets since October, and the results are now stable enough to discuss."),
        Utt(who: "A", text: "Sounds good.", gap: 0.4),
        Utt(who: "me", text: "In the first market, conversion went up a little, with no change in average order value. That is the result we hoped for.", gap: 0.4),
        Utt(who: "A", text: "Nice.", gap: 0.4),
        Utt(who: "me", text: "In the second market, conversion stayed flat, but the average order value dropped slightly. We think that is because of a competitor promotion that ran in the same weeks.", gap: 0.4),
        Utt(who: "A", text: "Okay, go on.", gap: 0.4),
        Utt(who: "me", text: "The third market is the interesting one. Conversion went down at first, then recovered after a while, and is now slightly above the baseline.", gap: 0.4),
        Utt(who: "A", text: "Interesting.", gap: 0.4),
        Utt(who: "me", text: "So my proposal is to roll out in the first market now, extend the test in the second, and keep watching the third until the end of January.", gap: 0.4),
        Utt(who: "A", text: "Yes, agreed. Let's do that.", gap: 0.5),
    ], lineDb: -40),
]

/// The same call with the far end's quiet lines at another level.
func louder(_ c: Case, _ name: String, _ note: String, quietDb: Double) -> Case {
    var v = Case(name: name, note: note,
                 utts: c.utts.map { u in var u = u; if u.db == -35 { u.db = quietDb }; return u })
    v.micRoomDb = c.micRoomDb; v.systemFloorDb = c.systemFloorDb; v.lineDb = c.lineDb
    v.vacuum = c.vacuum; v.echo = c.echo
    return v
}
/// C3 with the echo 1.3 s late, beyond the second or so LocalVQE's adaptive
/// filter reaches: cancellation leaves the echo in, and `process` must notice
/// and transcribe the raw tracks. Unlike C3 the far end's line is silent
/// between its lines (−75 dBFS, as Meet sends it), since the microphone's
/// floor is measured where the far end is silent and C3's −60 dBFS line
/// never is. With the echo this late most of those silences carry its tail,
/// so the call opens on six seconds of floor alone, which gives the first
/// half minute bare floor well beyond the tenth part the measure takes.
func echoTooLate(_ c: Case) -> Case {
    var v = Case(name: "C3b-echo-too-late-to-cancel",
                 note: "C3 with the echo 1.3 s late, out of LocalVQE's reach: the raw tracks must be transcribed.",
                 utts: c.utts)
    v.echo = (1300, c.echo!.gainDb); v.echoFallsBack = true; v.lead = 6
    return v
}
/// About sixteen minutes of an ordinary call on headphones: long enough for
/// Gemini to cut it in two (fourteen-minute pieces, cut at the quietest moment
/// of the half-minute before; `GeminiEngine`, `AudioSlicer`), with speech running
/// on through that half-minute, so a piece dropped or the stretch around the
/// cut transcribed twice shows as lines lost or found twice. The lines are put
/// together from parts by a seeded generator, so none repeats another.
func longCall() -> Case {
    var g = RNG(s: 1414)
    let who = ["the design team", "our support group", "the finance office", "the data platform crew",
               "marketing", "the mobile squad", "legal", "the billing owners", "the research group", "operations"]
    let did = ["will review", "has finished", "is still testing", "wants to rewrite", "needs more time for",
               "already approved", "plans to retire", "is worried about", "would like to simplify", "can take over"]
    let what = ["the onboarding flow", "the invoice export", "the search index", "the partner contracts",
                "the release checklist", "the warehouse tables", "the pricing page", "the alerting rules",
                "the customer survey", "the backup schedule"]
    let when = ["before Friday", "next week", "by the end of the month", "after the holidays", "this afternoon",
                "in January", "before the board meeting", "once the audit is over", "on Monday morning",
                "later this quarter"]
    let why = ["because the old one keeps breaking", "since customers keep asking about it",
               "so that nobody is blocked over the holidays", "because the auditors want to see it",
               "as the vendor contract runs out", "since it costs more than it should",
               "because the last attempt stalled", "so we can close the ticket backlog"]
    var seen = Set<String>(), utts: [Utt] = []
    while utts.count < LONG_LINES {
        var text = "\(g.pick(who)) \(g.pick(did)) \(g.pick(what)) \(g.pick(when))"
        if g.next() > 0 { text += ", \(g.pick(why))" }
        text = text.prefix(1).uppercased() + text.dropFirst() + "."
        guard seen.insert(text).inserted else { continue }
        utts.append(Utt(who: ["me", "A", "B"][utts.count % 3], text: text, gap: 0.6 + Double(g.next() + 1) * 0.2))
    }
    return Case(name: "CL-long-call-two-pieces",
                note: "About sixteen minutes on headphones, a clean line: Gemini cuts it in two just before the fourteenth minute.",
                utts: utts)
}
let LONG_LINES = 160

let cases: [Case] = baseCases + [
    louder(baseCases[1], "C0b-far-end-9dB-over-hum", "C0 at ~9 dB over the −40 dBFS line hum instead of ~5.", quietDb: -31),
    louder(baseCases[2], "C1b-acks-9dB-over-hum", "C1 with the acks ~9 dB over the hum instead of ~5.", quietDb: -31),
    echoTooLate(baseCases[3]),
    Case(name: "C4b-vacuum-tail-new-voices",
         note: "Like C4, but the vacuum covers only the last ~40% of the call, we are on mute through it, and the voices in it (C, D) speak only there, as labels that start afresh in a new piece of the transcription would.", utts: [
        Utt(who: "A", text: "Okay, let's get started. First item is the support backlog, which grew again this week."),
        Utt(who: "B", text: "Mostly the new partner integrations. Several of them changed their formats without telling us."),
        Utt(who: "me", text: "Do we have a list of which integrations broke? I would like to see whether it is the same partners as last month."),
        Utt(who: "B", text: "I will share it after the call. Most of them are the same, but one is new."),
        Utt(who: "A", text: "Then let's agree that we contact those partners directly this time, instead of only fixing the parsers."),
        Utt(who: "me", text: "Agreed. I can introduce you to the account managers."),
        Utt(who: "A", text: "Thank you. Second item is the hiring plan for the first quarter."),
        Utt(who: "B", text: "We have budget for a pair of analysts. The job descriptions are ready, but nobody has reviewed them yet."),
        Utt(who: "A", text: "I can review them tomorrow. One in each region, I think."),
        Utt(who: "me", text: "Fine with me. Someone is about to start cleaning my office, so I will go on mute for the rest of the call."),
        Utt(who: "C", text: "Hi all, I joined for the last item. The dashboard migration is mostly done.", gap: 2.5),
        Utt(who: "D", text: "What is blocking the rest of it?"),
        Utt(who: "C", text: "The remaining reports depend on the new warehouse tables, which land next week."),
        Utt(who: "D", text: "So realistically we finish in January."),
        Utt(who: "C", text: "Yes, mid January if nothing else slips. I will send a short status every Friday until then."),
        Utt(who: "D", text: "Good. And the old dashboards, do we switch them off at the same time?"),
        Utt(who: "C", text: "No, we keep them read only for one more month, so people can compare the numbers."),
        Utt(who: "D", text: "Okay, thanks. Let's stop here and pick the rest up on Thursday."),
    ], vacuum: (from: -1.0, db: -39), echoFallsBack: false),
    Case(name: "C4c-vacuum-tail-we-barely-speak",
         note: "Like C4b, but we say one short thing all call (<10% of the mic), go on mute, and a vacuum covers the last ~40%; the voices in it (C, D) speak only there.", utts: [
        Utt(who: "A", text: "Okay, let's get started. First item is the support backlog, which grew again this week."),
        Utt(who: "B", text: "Mostly the new partner integrations. Several of them changed their formats without telling us."),
        Utt(who: "A", text: "Do we have a list of which integrations broke? I would like to see whether it is the same partners as last month."),
        Utt(who: "B", text: "I will share it after the call. Most of them are the same, but one is new."),
        Utt(who: "A", text: "Then let's agree that we contact those partners directly this time, instead of only fixing the parsers."),
        Utt(who: "B", text: "Agreed. I can introduce you to the account managers."),
        Utt(who: "A", text: "Thank you. Second item is the hiring plan for the first quarter."),
        Utt(who: "B", text: "We have budget for a pair of analysts. The job descriptions are ready, but nobody has reviewed them yet."),
        Utt(who: "A", text: "I can review them tomorrow. One in each region, I think. Alex, anything from you?"),
        Utt(who: "me", text: "No, all good, thanks."),
        Utt(who: "C", text: "Hi all, I joined for the last item. The dashboard migration is mostly done.", gap: 2.5),
        Utt(who: "D", text: "What is blocking the rest of it?"),
        Utt(who: "C", text: "The remaining reports depend on the new warehouse tables, which land next week."),
        Utt(who: "D", text: "So realistically we finish in January."),
        Utt(who: "C", text: "Yes, mid January if nothing else slips. I will send a short status every Friday until then."),
        Utt(who: "D", text: "Good. And the old dashboards, do we switch them off at the same time?"),
        Utt(who: "C", text: "No, we keep them read only for one more month, so people can compare the numbers."),
        Utt(who: "D", text: "Okay, thanks. Let's stop here and pick the rest up on Thursday."),
    ], vacuum: (from: -1.0, db: -39), echoFallsBack: false),
    longCall(),
]

// Build --------------------------------------------------------------------
let out = URL(fileURLWithPath: CommandLine.arguments[2])
let wanted = Set(CommandLine.arguments.dropFirst(3))
if let unknown = wanted.subtracting(cases.map(\.name)).first {
    FileHandle.standardError.write(Data("no such case: \(unknown)\n".utf8)); exit(2)
}
for c in cases where wanted.isEmpty || wanted.contains(c.name) {
    var g = RNG(s: UInt64(c.name.utf8.reduce(7) { $0 &* 31 &+ UInt64($1) }))
    var placed: [(Utt, Double, Double, [Float])] = []
    var t = c.lead
    for u in c.utts {
        let speech = scaled(tts(voices[u.who]!, u.text), toDb: u.db ?? (u.who == "me" ? -26 : -24))
        let start = t + u.gap
        let end = start + Double(speech.count) / rate
        placed.append((u, start, end, speech)); t = end
    }
    let n = Int((t + 2.0) * rate)
    var mic = [Float](repeating: 0, count: n), sys = [Float](repeating: 0, count: n)
    for (u, start, _, speech) in placed {
        let i0 = Int(start * rate)
        for (k, v) in speech.enumerated() where i0 + k < n {
            if u.who == "me" { mic[i0 + k] += v } else { sys[i0 + k] += v }
        }
    }
    let sysFloor = scaled(white(n, &g), toDb: c.systemFloorDb)
    for i in 0..<n { sys[i] += sysFloor[i] }
    if let db = c.lineDb { let l = lineNoise(n, db: db, &g); for i in 0..<n { sys[i] += l[i] } }
    if let e = c.echo { let y = echo(of: sys, delayMs: e.delayMs, gainDb: e.gainDb); for i in 0..<n { mic[i] += y[i] } }
    let room = scaled(pink(n, &g), toDb: c.micRoomDb)
    for i in 0..<n { mic[i] += room[i] }
    if let v = c.vacuum {
        // A negative start counts from the end of our last line.
        let lastMe = placed.filter { $0.0.who == "me" }.map { $0.2 }.max() ?? 0
        let i0 = Int((v.from < 0 ? lastMe - v.from : v.from) * rate); let vac = vacuum(n - i0, db: v.db, &g)
        for i in 0..<vac.count { mic[i0 + i] += vac[i] }
    }

    let dir = out.appendingPathComponent(c.name)
    try? FileManager.default.removeItem(at: dir)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for (name, x) in [("mic.caf", mic), ("system.caf", sys)] {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let f = try! AVAudioFile(forWriting: dir.appendingPathComponent(name), settings: fmt.settings,
                                 commonFormat: .pcmFormatFloat32, interleaved: false)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { buf.floatChannelData![0][i] = x[i] }
        try! f.write(from: buf)
    }
    let meta: [String: Any] = [
        "files": ["mic": "mic.caf", "system": "system.caf"],
        "start_offset_ms": ["mic": 0, "system": 0],
        "duration_seconds": Int(Double(n) / rate),
        "title": "Synthetic live test \(c.name)",
    ]
    try! JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        .write(to: dir.appendingPathComponent("meta.json"))
    let truth: [[String: Any]] = placed.map { u, s, e, _ in
        ["who": u.who, "side": u.who == "me" ? "me" : "them", "start": s, "end": e, "text": u.text]
    }
    var truthFile: [String: Any] = ["note": c.note, "utterances": truth]
    if let f = c.echoFallsBack { truthFile["echo_falls_back"] = f }
    try! JSONSerialization.data(withJSONObject: truthFile, options: [.prettyPrinted, .sortedKeys])
        .write(to: dir.appendingPathComponent("truth.json"))
    print("\(c.name): \(String(format: "%.1f", Double(n) / rate)) s, \(placed.count) utterances")
}
