# Speaker attribution in a noisy room and on a noisy line

2026-12-11

## Why

`SpeakerAttribution` decides me or them for each utterance by which source
track was louder under it, and counts nothing under an absolute floor of about
−46 dBFS. That floor assumes a quiet room on our side and a quiet line on
theirs. Two kinds of steady sound break the assumption.

**A noisy room.** In `2026.10.05-0905` a vacuum cleaner held the MacBook Air's
mic at −39 dBFS for six minutes, from 26:13 until the input moved to AirPods.
Every bucket of it cleared the floor. We said almost nothing, almost certainly
on mute, so the mic's 90th percentile, the level it is normalized against, was the
noise itself, and the noise read as loud speech under every utterance. All 50
far-end utterances of the last five minutes came out as `me A` to `me E`, and
Meet, which names only far-end labels, named none of them.

**A noisy line.** The far end's track has a room too. A line that hums at
−40 dBFS clears the absolute floor everywhere, and where the far end mostly
listens, its 90th percentile is the hum. The hum then normalizes to about 1
and outweighs our voice under every utterance of ours: presenting over such a
line, we become the far end.

## What changes

### 1. A floor for the room around each bucket

Speech stops between words; a vacuum, a fan or a running tap does not. So a
bucket counts as speech only where it also stands three times, about 10 dB,
over the quietest tenth of the 30 seconds around it. The floor is worked out
once a second. In a quiet room the absolute floor is the higher of the two and
nothing changes. `isSilent`, the normalization reference and the echo gate's
own estimate (`withoutEcho`, which counts line noise as well as speech on
purpose) are unchanged. The mic read without its echo keeps the floors of the
mic as recorded: worked out again, the buckets the gate dropped to silence
would be the quietest tenth of every window.

### 2. The far end's line, weighed only against a mic that heard us

Applied to both tracks everywhere, the room floor fixes the noisy line and
breaks a quiet far end on it. A far end speaking 5 dB over a humming line
stays under three times the hum, reads as having said nothing, and the rule
that an utterance the far end said nothing over is ours takes every word of
it.

So on the far end's track the room counts in one place only: the first-pass
comparison of an utterance in which the mic heard us over our own room. There
the question is whether the far end's line, hum included, outweighs us, and
the hum must not. Everywhere else the far end's track counts as recorded,
against the absolute floor:

- in the first pass where the mic heard nothing of us, because the far end's
  track is then all there is to go on;
- in the vote, where a reading of "them" counts only if the far end's track
  held speech for half the utterance: over its room, a quiet far end on a
  humming line would not vote at all;
- in the one-track rule, which by design reads the mic without the echo gate
  and, like the vote, the far end's track as recorded.

The mic is read over its room everywhere.

## Alternatives

| | Room floor on the mic | Room floor on the far end's track |
|---|---|---|
| Before this change | no | no |
| Room floor on both tracks (this PR's first commit) | yes | everywhere |
| (a) Mic only | yes | nowhere |
| (b) Both, and a far end under its room but over the absolute floor is undecided rather than ours | yes | everywhere |
| **(c) This design** | yes | only in the first pass, where the mic heard us |

(b) fails on its own terms: while the far end's line hums, our own utterances
also find the far end "under its room but over the floor", become undecided,
and fall to the far end with everything else.

## Evidence

The ten synthetic calls of 11 December 2026 were built for the cases above and
run through `amanu process` with the Gemini engine, each in a folder of its
own. Voices are macOS `say` (Daniel for us; Samantha, Karen, Rishi and Moira
for the far end), at −26 dBFS on the mic and −24 dBFS on the far end's track.
Under them: a room at −63 dBFS of pink noise on the mic, −75 dBFS of white
noise on the far end's track (−60 dBFS in the call with echo), and where a case
calls for it, a line hum of 50 Hz and its harmonics with pink noise at −40
dBFS, a vacuum (pink noise around 450 Hz with a motor whine) at −39 dBFS, or
the far end's track played back into the mic 150 ms late at −14 dB with a ring.
Every utterance of the transcript was matched to the scripted line it overlaps
most and scored by side.

| Call | Before | First commit | (a) | (b) | (c) |
|---|---|---|---|---|---|
| Ordinary call on headphones | 8/8 | 8/8 | 8/8 | 8/8 | 8/8 |
| Quiet far end, 5 dB over a humming line | 8/8 | 4/8 | 8/8 | 4/8 | 8/8 |
| The same, 9 dB over | 8/8 | 8/8 | 8/8 | 8/8 | 8/8 |
| We present; the far end acknowledges quietly, 5 dB over its hum | 12/12 | 7/12 | 12/12 | 6/12 | 12/12 |
| The same, 9 dB over | 12/12 | 12/12 | 12/12 | 6/12 | 12/12 |
| A far end talking almost without pause on the speakers; our backchannels in its echo | 9/9 | 9/9 | 9/9 | 9/9 | 9/9 |
| A vacuum over 85% of the call | 14/14 | 15/15 | 14/14 | 14/14 | 14/14 |
| A vacuum over the last 40%, new voices in it, we speak a sixth of the call | 17/17 | 16/16 | 17/17 | 17/17 | 17/17 |
| **A vacuum over the last 40%, new voices in it, we barely speak (0905)** | 13/17 | 17/17 | 17/17 | 17/17 | 17/17 |
| **We speak 75%; the far end listens over a humming line** | 5/10 | 10/10 | 5/10 | 5/10 | 10/10 |

Two of the vacuum calls came out right before the change too. Read from the
code, not measured: where we speak a sixth of the call, the mic's 90th
percentile is our voice, so the vacuum normalizes low; where the vacuum covers
nearly all of the far end's speech, the echo gate takes the vacuum for the
far end's echo and removes it. 0905 had neither: we said almost nothing, and
the vacuum covered six minutes of a call over half an hour long.

In October, before the echo gate and the one-track rule existed, the first
commit alone was replayed over the sixteen sessions then in `~/Recordings`:
all 50 utterances of 0905 went to the far end, and no other session changed
the side of a single utterance. That replay has not been repeated for (c).

## Known limits

- The calls are synthetic: synthesized voices pause more regularly than
  people do, each call is one Gemini piece, and the noises are generated.
  Real lines often pass through noise suppression first.
- "The mic heard us" is anything over the mic's own floor. Typing under a quiet
  far end on a humming line reads that far end over its room, where it reads as
  nothing or next to nothing, and the utterance comes to us. Measured offline
  on the quiet-far-end call with keystrokes added to the mic (10 ms clicks
  every 0.18 s, a 100 ms bucket of them at −44.5 dBFS or louder): all four of
  the far end's utterances came to us, where the fork before this PR kept them;
  clicks at −51 dBFS, under the absolute floor, changed nothing. With one click
  or one short remark of ours in each of its utterances, the first pass read
  two of the four as ours; the vote tied two to two, and a tie keeps the voice
  on the far side, so all four stayed there. How loud real keystrokes are on
  our mics has not been measured. A stronger test, the mic at least a quarter
  of the far end's reading at the absolute floor, mended every one of these and
  kept the ten calls right when they were read again offline, but was not taken
  without a replay over real recordings.
- Our own voice over a steady room noise counts only where it stands about
  10 dB over it.
- For about 12 seconds after a noise starts, and as long before it stops,
  the window holds more than a tenth of quiet, and the bucket is read the old
  way.
- The reference stays the track's 90th percentile, so on a mic that is
  mostly noise it is still the noise level. Only the floor keeps that noise
  out.

## Tests

In `SpeakerAttributionTests`:

- *A steady noise louder than the speech floor does not take the far end's
  voices* — the vacuum, on the mic.
- *A quiet far end on a humming line is not taken for us* — fails with the
  room floor on the far end's track everywhere.
- *Our voice over a far end's humming line is not taken for theirs* — fails
  without a room floor on the far end's track.
- *Typing through a quiet far end's utterance on a humming line does not
  take its voice* — fails with the far end's track read over its room in the
  vote or in the one-track rule.
