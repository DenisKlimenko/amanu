# The live pass: what only this fork has

`live-pass.md` covers amanu as upstream ships it. This page covers what this
fork adds and only a real call, a real device or another application can
exercise. Each check names the failure it would catch. When a feature goes
upstream, its check moves into `live-pass.md` with it.

What can be synthesized is not here. Attribution on top of Gemini's labels
(the far end's echo, a vacuum on mute, an utterance only one track carried),
Gemini's re-asks and its pieces, and a transcription that waits for the
service are covered by `swift test` and by `Tests/live`.

Check first that nothing is being recorded, as `live-pass.md` says under
"Before you start".

## F. A real call

**F1 — A Meet call in Dia records.** Join a Google Meet call in Dia. A
recording starts within about fifteen seconds and is named after Dia. Catches
Dia's audio service no longer counted as a call app.

**F2 — Meet's names.** With the Meet extension on, in a call with at least two
other people who each speak: the far end's labels come out as their Meet names
in `speakers.json`. Then `amanu process --again` on a copy of the session (not
in the recordings folder): the names survive. Catches the speaking indicator
no longer read, and names lost to a second transcription.

**F3 — The recording finds its meeting.** A Meet call that a calendar event
links to is named after that event; one that no event links to is named after
the title Meet shows. An event on a calendar that is not chosen in Settings
names nothing. Catches the calendar matching and the calendar choice.

**F4 — A FaceTime call handed over from the iPhone.** The recording is named
FaceTime, and our side is in the transcript at about the level of the ordinary
microphone, not 20 dB under it. Catches the raw capsules written unamplified.

**F5 — AirPods coming and going.** During a call, take the AirPods out and put
them back, twice. `mic.caf` keeps the whole call: no stretch of our side is
missing from the transcript. Catches the raw microphone losing seconds on a
route change, or coming back dead.

**F6 — A recording begun in silence.** Start a recording with nothing playing
and nobody speaking, then speak and play something. Both tracks have frames
from the start. Catches the system tap waiting for audio before either track
gets one.

**F7 — Speakers without a call.** Play music on the built-in speakers for a
minute with no call. No recording starts. Catches Siri's self-trigger
detector (`corespeechd`) counted as a call.

**F8 — A transcription that fails offline.** Turn the network off before a
recording ends. The menu bar marks it as not transcribed; turn the network on
and it is transcribed within a few minutes without being asked. Catches
recordings left untranscribed until the next launch.

**F9 — The echo check on a real call.** Take a call of a few minutes on the
built-in speakers at an ordinary volume, with the far end talking, and another
on AirPods. In each
session's `meta.json`, `audio_echo_cancellation` carries `suppression_db`:
on the speakers `echo_heard` is true and `suppression_db` is below −5 (calls
in December 2026 gave −5.6 to −17), with no `fell_back_to_raw_audio`; on the
AirPods `echo_heard` is false. `transcribe.log` has one line saying the same.
If it fell back, `suppression_db_by_minute` tells which: every minute near 0
is LocalVQE losing the echo, which the fallback is for; a run of minutes well
below −5 and the rest near 0 (above −3, counted in `weak_minutes`) is a
cancellation that worked for part of the call and lost the echo after, worth
looking at with the session's log. Catches the check
measuring nothing on real tracks, a working cancellation sent back to the
raw tracks, and a headphones call taken for echo.
