# Live tests

Synthetic calls put through a built `amanu process` — with the real config,
keys and services of the Mac it runs on — and scored by what was said in them.

More and more changes reach amanu that nobody reads line by line: pull requests
written by an agent, large merges. What they break is often the pipeline as a
whole — a recording goes in, and a transcript with the right sides, names and
a summary should come out — and the services a config names change what a
model does under the same name with no change on our side. These tests watch
for both, so that what is left to a person by hand is only what cannot be
synthesized.

## Three levels

1. **`swift test`**: free and deterministic, the cloud replaced by `StubHTTP`
   and the home folder by `Home.scoped`. Opt-in tests behind `AMANU_RUN_*`
   drive a real device; they light the microphone and switch AirPods into
   headset mode, so an agent runs them only after the person it works for has
   said that now they will disturb nothing.
2. **This folder**: the real engine and backends. A cloud engine costs money
   and answers the same audio a little differently each time, so a run is
   judged against a reference, not pass or fail.
3. **By hand**: capture from real devices, the system-audio tap, privacy
   grants, auto-record noticing a call, anything read from another app while
   the call runs — `docs/testing/live-pass.md`, and in a fork,
   `docs/testing/live-pass-fork.md` for what only the fork has.

When an agent finishes a change, it proposes the tests the change deserves
(see `CLAUDE.md`); the person it works for picks.

## Running

```sh
python3 -I Tests/live/run.py --max-audio-minutes 40                 # the whole set, against the reference
python3 -I Tests/live/run.py --max-audio-minutes 5 CC-control       # one case
python3 -I Tests/live/run.py --max-audio-minutes 90 --reference     # three passes that set the reference
python3 -I Tests/live/run.py --max-audio-minutes 40 --scheduled     # what a scheduler calls
python3 -I Tests/live/run.py --self-check                           # the scoring alone, free
```

Without `--binary` it builds the checkout with `make build` (release, with
LocalVQE; set `ARCHS=arm64` where only the Command Line Tools are installed)
and refuses a checkout with uncommitted changes, since the result names the
build by its commit. `--binary` tests a given `amanu` instead, named by its
SHA-256.

`--max-audio-minutes` (or `AMANU_LIVE_MAX_AUDIO_MINUTES`) is required: only
the person paying knows what a minute costs with their engine, so there is no
default, and an agent that offers a run quotes its minutes and their price.
The whole set is about 28 minutes of audio, `--reference` three times that.
Naming and the summary call their backends too, about twice a case. With
Gemini through an AI Studio key a minute cost about a cent at the end of 2026.

What it is careful about:

- Each case runs on a copy in an empty parent folder of its own, never in the
  recordings folder: `process` recovers every interrupted session beside the
  one it is given, and there it would adopt or delete real ones.
- It waits while a recording is in progress, before the build and before
  each case, and gives up after three hours of waiting in all.
- One run at a time, by a lock that goes with the process.
- It refuses a config with an `on_stop` hook, which `process` would fire on
  the synthetic sessions.
- Twenty minutes per case, then `process` is stopped with everything it
  started: a summary backend's CLI left running would go on spending.
- `say` writes to files, so nothing is played aloud and the microphone is
  never opened. The installed application is left alone.

With analytics on in the config, a run reports its sessions like real ones.

## Cases

A case is a definition in `synth.swift`: who speaks (macOS `say` voices), what
they say, at what level and after what gap, and what the room, the line, the
speakers and a vacuum cleaner add. The generator writes what amanu writes while
recording — `mic.caf` and `system.caf` at 48 kHz, `meta.json` — and
`truth.json`, the text and side of every utterance. `meta.json` carries no
start time, so nothing that matches a recording to the calendar or a Meet call
by time can put a real person's name on a synthetic voice; naming from those
sources is not exercised here.

Ten cases of about a minute each cover attribution: a quiet far end over a
humming line, a listener who only acknowledges, the far end on laptop speakers
coming back as echo, a vacuum cleaner while we are on mute. `CL-long-call-two-pieces`
is about sixteen minutes, long enough for Gemini to cut it in two, with speech
running on through the half-minute where the cut falls.
`C3b-echo-too-late-to-cancel` is C3 with its echo 1.3 s late, out of the echo
canceller's reach, and the far end's line silent when nobody there speaks: `process` must see that the echo was left in and transcribe
the raw tracks (`fell_back_to_raw_audio` in meta.json). `CC-control` is the
ordinary call.

Utterances are found by their words, so their words have one spelling: no
numbers, which come back as digits, and no interjections, which Gemini writes
as "Mmh" or "Mhm" — an acknowledgement is "Sure" or "Right".

The tracks are generated on every run and never committed (about 600 MB). The
speech is not regenerated: `say` voices change without a macOS update, so each
clip is spoken once and kept in `~/Library/Application Support/amanu-live/speech/`,
and the first run on a Mac spends about ten minutes speaking them. A voice the
Mac lacks stops the run rather than being read in the default voice.

## Scoring

For each case, from the transcript read as one run of words, without case or
punctuation:

- **lost**: utterances not found. An utterance is found where at least 70% of
  its words come in their order, close together — all of them for three words
  or fewer;
- **wrong side**: utterances found under any label but their own side's
  (`me…` for ours, `them…` for theirs; the engine's bare `A` is wrong for
  both), by the segment holding most of their words;
- **twice**: utterances found again in what is left once each was found once;
- **extra words**: the transcript's words outside every utterance found —
  speech made out of the vacuum or the echo, or text the engine added.

Segment times play no part. The step itself is also checked: `process` must
exit 0 with a transcript, and the state line it prints last must not say
`pending` or `failed` for the names or the summary. Where a case says whether
echo cancellation must fall back to the raw tracks, meta.json must say it did
just that.

**The reference** is, for each case, the median of each count over three
passes of one build, with their spread as the tolerance — never less than one
utterance, or three extra words. A case is worse when a count goes over its
median by more than its tolerance; the run is worse too when a count summed
over its cases goes over the summed medians by more than the summed spreads,
or twice the floor. The reference stays fixed: only the person running the
tests resets it, with `--reference`, after accepting a change — a new model or
config, a deliberate change of behaviour, a change to these tests. A case gets
a reference only when all three passes scored it under one engine, model,
config and set of tracks.

Each result records the build, macOS, the hash of `run.py`, of the config
(without the keys that cannot reach a session folder, listed in `run.py`), of
each case's generated files, and the engine and model. A case whose hashes,
engine or model differ from its reference's is not comparable: a change to the
scoring cannot quietly pass from then on.

## Outcomes

`run.py` exits with the first outcome in this list that any case got:

| code | outcome | meaning |
|---|---|---|
| 17 | could not run | no ceiling or over it, `on_stop`, uncommitted changes, a failed build, a missing voice, the lock, three hours of waiting |
| 13 | timed out | a case hit twenty minutes; from outside, a service that never answers looks the same as a hang |
| 12 | failed | `process` exited non-zero, no transcript, echo cancellation that did not run or fell back other than the case says (C3b fails for good with `offline_echo_cancellation` off), or names or the summary `failed` or `pending`. A transcription the service refused is a failure too: from outside, a request we broke is refused just like a missing key |
| 11 | worse | over the reference's tolerance, in a case or summed |
| 14 | inconclusive | the transcript is fine, but names or the summary were `deferred`, or failed on a lapsed CLI sign-in |
| 15 | not comparable | the build's config, tests, tracks, engine or model differ from the reference's: take this as the new one? |
| 16 | no reference | make one with `--reference`? |
| 10 | pass | |

Results go to `~/Library/Application Support/amanu-live/runs/<time>-<pid>/`:
`report.md`, `result.json`, and each case's session folder without its audio,
so a failure can be read without paying for it again. The reference is
`reference.json` beside them.

## Scheduled runs

`--scheduled` compares the run's stamp — build, macOS, config, tests, every
case's tracks — with that of the last pass of the whole set. If anything
changed, it runs the whole set; if nothing did, `CC-control` alone, which still
catches a service changing what a model does under the same name. A set that
came out anything but a pass runs in full next time, until it passes or the
reference is reset: any outcome of any run but a pass (10) or could not run (17) forgets the last pass.

The scheduler fetches and checks out the branch's tip, detached, in a worktree
of its own before calling `run.py`, so the tested build is the latest and
nobody's checkout moves. Any scheduler will do as long as every exit but 10
reaches a person in a way they cannot miss. A scheduler that has stopped
cannot report itself, so something else should notice when the newest run
that passed — `runs/*/result.json` with `"outcome": 10` — is older than about
forty days.

## On a pull request

When a pull request touches transcription, attribution, naming or the summary,
an agent offers a run of the set on its build and on the base's, the same day.
The base's checkout runs both — its own build, then the pull request's with
`--binary` — so a pull request that changes these tests is not judged by its
own change of them. The pull request made things worse where its build is
worse than the reference and the base's is not; where both are worse, the
service has moved, and the two runs' counts are compared case by case instead.
