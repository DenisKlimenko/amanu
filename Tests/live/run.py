#!/usr/bin/env python3
"""Live tests: synthetic calls through a built `amanu process`, with the real
config and services, scored by what was said in them. README.md beside this
file says what they are for and how to read the outcome.

    python3 -I Tests/live/run.py --max-audio-minutes N [--binary PATH] [--reference] [--scheduled] [case ...]
"""
import argparse, difflib, fcntl, hashlib, json, os, pathlib, platform, re, shutil, signal, statistics, subprocess, sys, time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent
STATE = pathlib.Path.home() / "Library/Application Support/amanu-live"
CONFIG = pathlib.Path.home() / ".config/amanu/config.json"
CONTROL = "CC-control"
COUNTS = ("lost", "wrong_side", "twice", "extra")
# The share of an utterance's words that finds it. The lowest share of a real
# find in the first fifty calls scored was 0.88; an utterance of three words
# or fewer needs all of them.
SHARE = 0.7
# The least tolerance of each count, so that one wobble a reference never saw
# does not fail a case; doubled for a count summed over the cases.
FLOOR = {"lost": 1, "wrong_side": 1, "twice": 1, "extra": 3}
CASE_LIMIT = 20 * 60
WAIT_LIMIT = 3 * 3600
# Config keys that cannot change what `amanu process` writes into a session
# folder: capture, the menu bar, the windows, analytics. Left out of the
# config's hash so that a toggle in the menu bar keeps the reference comparable.
# `calendar` and `calendars` name speakers by time, and a synthetic case has
# no start time to match.
IGNORED_KEYS = {"analytics", "auto_record", "calendar", "calendars", "dock_icon", "interface_language",
                "live_transcription", "menu_bar_icon", "mic_voice_processing", "recordings_dir",
                "system_audio", "window"}
# What `claude` and `codex` print when nobody is signed in (LLMBackend.signedOutMarkers).
SIGNED_OUT = ("please run /login", "run codex login", "not logged in", "oauth session expired",
              "oauth token expired", "oauth token revoked", "access token could not be refreshed")
OUTCOMES = {17: "could not run", 13: "timed out", 12: "failed", 11: "worse", 14: "inconclusive",
            15: "not comparable", 16: "no reference", 10: "pass"}
SEVERITY = list(OUTCOMES)  # the order above: a run exits with the first any case got


class CouldNotRun(Exception):
    pass


def sha(data):
    return hashlib.sha256(data).hexdigest()


def git(*args):
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True, check=True).stdout.strip()


# Scoring ---------------------------------------------------------------------

def words(text):
    text = text.lower().replace("'", "").replace("’", "")
    return ["okay" if w == "ok" else w for w in re.findall(r"[a-z0-9]+", text)]


def side(label):
    head = (label.split() or [""])[0]
    return head if head in ("me", "them") else None


def align(utts, stream):
    """Each utterance's words matched in order against `stream`, a list of
    (word, position in the transcript): {utterance: [positions]}."""
    truth = [(w, i) for i, u in enumerate(utts) for w in words(u["text"])]
    sm = difflib.SequenceMatcher(None, [w for w, _ in truth], [w for w, _ in stream], autojunk=False)
    got = {}
    for a, b, n in sm.get_matching_blocks():
        for k in range(n):
            got.setdefault(truth[a + k][1], []).append(stream[b + k][1])
    return got


def score(utts, segments):
    """Lost, wrong side and twice count utterances; extra counts the
    transcript's words that lie in no utterance found. Times play no part."""
    stream = [(w, j) for j, s in enumerate(segments) for w in words(s["text"])]
    label_at = [segments[j]["speaker"] for _, j in stream]
    need = [len(words(u["text"])) for u in utts]

    def place(pos):
        """Where an utterance is: the longest run of its matched words with at
        most two others between neighbours. The alignment can lend it a few
        words from elsewhere — from a stretch transcribed twice, where the
        long case's lines share most of their words — and a span from the
        first of them to the last would swallow that stretch whole."""
        runs = [[pos[0]]]
        for k in pos[1:]:
            (runs[-1].append(k) if k - runs[-1][-1] <= 3 else runs.append([k]))
        return max(runs, key=len)

    def found(stream_part):
        places = {i: place(p) for i, p in align(utts, stream_part).items()}
        return {i: p for i, p in places.items() if len(p) >= (need[i] if need[i] <= 3 else SHARE * need[i])}

    # First in order; then what is left of the transcript, which finds an
    # utterance the engine put out of order, or a stretch transcribed twice.
    first = found([(w, k) for k, (w, _) in enumerate(stream)])
    covered = set()
    for p in first.values():
        covered.update(range(p[0], p[-1] + 1))
    second = found([(w, k) for k, (w, _) in enumerate(stream) if k not in covered])
    for p in second.values():
        covered.update(range(p[0], p[-1] + 1))

    def label(p):
        return max(sorted(set(label_at[k] for k in p)), key=lambda l: sum(label_at[k] == l for k in p))

    out = {"lost": [], "wrong_side": [], "twice": [], "extra": []}
    for i, u in enumerate(utts):
        places = [d[i] for d in (first, second) if i in d]
        if not places:
            out["lost"].append(u["text"])
            continue
        if len(places) > 1:
            out["twice"].append(u["text"])
        labels = [label(p) for p in places]
        if any(side(l) != u["side"] for l in labels):
            out["wrong_side"].append(f'{u["side"]} as {" / ".join(labels)}: {u["text"]}')
    out["extra"] = [stream[k][0] for k in range(len(stream)) if k not in covered]
    return out


# Running ---------------------------------------------------------------------

def recordings_in_progress(recordings):
    """A recording is in progress where `.recording.json` has no meta.json
    beside it and its process is alive (RecordingSession.inProgress)."""
    busy = []
    for manifest in recordings.glob("*/.recording.json"):
        if (manifest.parent / "meta.json").exists():
            continue
        try:
            os.kill(int(json.loads(manifest.read_text())["pid"]), 0)
            busy.append(manifest.parent.name)
        except (OSError, ValueError, KeyError):
            pass
    return busy


def wait_while_recording(recordings, waited):
    while busy := recordings_in_progress(recordings):
        if waited[0] >= WAIT_LIMIT:
            raise CouldNotRun(f"a recording kept the run waiting {WAIT_LIMIT // 3600} hours: {busy[0]}")
        print(f"waiting: recording in progress ({busy[0]})", flush=True)
        time.sleep(60)
        waited[0] += 60


def kill_tree(pid):
    """Everything `amanu process` started goes with it: a summary backend's
    CLI left running would go on spending. By parent, not by process group:
    Foundation's Process gives every child a group of its own."""
    kids = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    for k in kids:
        kill_tree(int(k))


def build(log):
    if git("status", "--porcelain"):
        raise CouldNotRun("the checkout has uncommitted changes, and the result names the build by its commit")
    commit = git("rev-parse", "HEAD")
    print(f"building {commit[:12]} with make build (log: {log})", flush=True)
    with open(log, "w") as f:
        if subprocess.run(["make", "build"], cwd=ROOT, stdout=f, stderr=subprocess.STDOUT).returncode:
            raise CouldNotRun(f"make build failed; see {log}")
    archs = os.environ.get("ARCHS", "arm64 x86_64").split()
    bindir = subprocess.run(["swift", "build", "-c", "release", *[x for a in archs for x in ("--arch", a)],
                             "--show-bin-path"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.strip()
    return pathlib.Path(bindir) / "amanu", commit


def generate(out, names):
    synth = out.parent / "synth"
    subprocess.run(["swiftc", "-O", str(HERE / "synth.swift"), "-o", str(synth)], check=True)
    r = subprocess.run([str(synth), str(STATE / "speech"), str(out), *names], capture_output=True, text=True)
    if r.returncode:
        raise CouldNotRun(f"generating the cases failed: {r.stderr.strip() or r.stdout.strip()}")
    cases = {}
    for d in sorted(p for p in out.iterdir() if p.is_dir()):
        files = sorted(d.iterdir())
        cases[d.name] = {
            "dir": d,
            "hash": sha(b"".join(f.name.encode() + sha(f.read_bytes()).encode() for f in files)),
            "seconds": json.loads((d / "meta.json").read_text())["duration_seconds"],
            "utterances": json.loads((d / "truth.json").read_text())["utterances"],
            "echo_falls_back": json.loads((d / "truth.json").read_text()).get("echo_falls_back"),
        }
    return cases


def run_case(binary, case, parent):
    """One case in an empty parent folder of its own: `process` recovers every
    interrupted session it finds beside the one it is given, so run in the
    recordings folder it would adopt or delete real ones."""
    parent.mkdir(parents=True)
    session = parent / case["dir"].name
    subprocess.run(["cp", "-cR", str(case["dir"]), str(session)], check=True)
    with open(parent / "process.out", "w") as f:
        p = subprocess.Popen([str(binary), "process", str(session)], cwd=parent, stdout=f, stderr=subprocess.STDOUT)
        try:
            code = p.wait(CASE_LIMIT)
        except subprocess.TimeoutExpired:
            kill_tree(p.pid)
            p.wait()
            code = None
    for f in session.iterdir():
        if f.suffix in (".caf", ".m4a", ".wav"):
            f.unlink()
    return code, (parent / "process.out").read_text(), session


def judge_run(code, out, session, echo_falls_back=None):
    """(outcome or None, why) from what `amanu process` did, before scoring."""
    if code is None:
        return 13, f"stopped after {CASE_LIMIT // 60} minutes"
    tail = "\n".join(out.strip().splitlines()[-6:])
    if code != 0:
        return 12, f"amanu process exited {code}:\n{tail}"
    states = re.findall(r"transcript: (\w+).*?names: (\w+).*?summary: (\w+)", out)
    if not (session / "transcript.json").exists() or not states or states[-1][0] != "done":
        return 12, f"no transcript:\n{tail}"
    meta = json.loads((session / "meta.json").read_text())
    # A case that says whether the echo check must send it back to the raw
    # tracks fails when it did otherwise, or when cancellation never ran.
    if echo_falls_back is not None:
        aec = meta.get("audio_echo_cancellation") or {}
        if "frames" not in aec:
            return 12, f"echo cancellation did not run: {aec.get('skipped', 'off in the config')}"
        if bool(aec.get("fell_back_to_raw_audio")) != echo_falls_back:
            return 12, (f"echo check: fell back to the raw tracks {bool(aec.get('fell_back_to_raw_audio'))}, "
                        f"expected {echo_falls_back} (suppression {aec.get('suppression_db')} dB, "
                        f"echo {aec.get('echo_over_floor_db')} dB over the floor)")
    later = []
    # The state line `process` prints last is the binary's own verdict on
    # which steps are on: `pending` there is a step on that nobody tried.
    for step, state, key in (("names", states[-1][1], "speakers"), ("summary", states[-1][2], "summary")):
        because = str(meta.get(f"{key}_failed_because", ""))
        if state == "pending":
            return 12, f"{step}: on, but never tried"
        if state == "failed" and not any(m in because.lower() for m in SIGNED_OUT):
            return 12, f"{step} failed: {because}"
        if state in ("failed", "deferred"):
            later.append(f"{step} {state}: {because or 'a backend could not be reached'}")
    return (14, "; ".join(later)) if later else (None, "")


def self_check():
    """The scoring against transcripts made wrong on purpose."""
    utts = [{"side": "them", "text": "Morning everyone. Let's start with the release status today."},
            {"side": "me", "text": "Sure."},
            {"side": "me", "text": "The build went out yesterday evening, and we have seen no crash reports."},
            {"side": "them", "text": "That matches what I see in the dashboard since the rollout began."}]
    seg = lambda who, i: {"speaker": who, "text": utts[i]["text"]}
    same = [seg("them A", 0), seg("me", 1), seg("me", 2), seg("them B", 3)]
    assert counts(score(utts, same)) == dict.fromkeys(COUNTS, 0)
    assert counts(score(utts, [same[0], same[1], same[3]]))["lost"] == 1
    assert counts(score(utts, [same[0], same[1], same[2], same[2], same[3]]))["twice"] == 1
    assert counts(score(utts, [same[0], seg("them A", 1), seg("A", 2), same[3]]))["wrong_side"] == 2
    assert counts(score(utts, same + [{"speaker": "me", "text": "Hoover noise words here."}]))["extra"] == 4
    assert counts(score(utts, [same[2], same[0], same[1], same[3]])) == dict.fromkeys(COUNTS, 0)  # out of order
    # The long case's lines share most of their words: a stretch of them
    # transcribed twice is still found twice, and a line made up of the same
    # words is still extra.
    parts = (("the design team", "legal", "operations"), ("will review", "has finished", "plans to retire"),
             ("the search index", "the pricing page", "the backup schedule"), ("next week", "in January"))
    lines = [{"side": "me", "text": f"{a} {b} {c} {d}."} for a in parts[0] for b in parts[1] for c in parts[2]
             for d in parts[3]]
    segs = [{"speaker": "me", "text": u["text"]} for u in lines]
    for k in (5, 20, 40):
        assert counts(score(lines, segs[:k] + segs[k - 2:k] + segs[k:]))["twice"] == 2
        made_up = {"speaker": "me", "text": "The search index has finished legal next week."}
        assert counts(score(lines, segs[:k] + [made_up] + segs[k:]))["extra"] >= 7
    misheard = {"speaker": "me", "text": "The bill went out yesterday evening and we have seen no crash report."}
    assert counts(score(utts, [same[0], same[1], misheard, same[3]]))["lost"] == 0
    assert counts(score(utts, [same[0], {"speaker": "me", "text": "Shore."}, same[2], same[3]]))["lost"] == 1
    print("scoring self-check passed")


def counts(s):
    return {c: len(s[c]) for c in COUNTS}


def tolerance(ref, c):
    return max(FLOOR[c], ref["spread"][c])


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--max-audio-minutes", type=float, default=os.environ.get("AMANU_LIVE_MAX_AUDIO_MINUTES"),
                    help="refuse a run whose cases add up to more minutes of audio than this; required, no default")
    ap.add_argument("--binary", help="test this amanu instead of building the checkout")
    ap.add_argument("--reference", action="store_true", help="three passes that set the reference")
    ap.add_argument("--scheduled", action="store_true",
                    help="the whole set if anything changed since the last pass, the control call alone if not")
    ap.add_argument("--self-check", action="store_true", help="check the scoring and exit")
    ap.add_argument("cases", nargs="*")
    a = ap.parse_args()
    if a.self_check:
        return self_check()

    STATE.mkdir(parents=True, exist_ok=True)
    run_dir = STATE / "runs" / f'{time.strftime("%Y-%m-%d-%H%M%S")}-{os.getpid()}'
    run_dir.mkdir(parents=True)
    work = run_dir / "work"
    work.mkdir()
    result = {"started": time.strftime("%Y-%m-%d %H:%M"), "cases": {}, "notes": []}
    try:
        code = run(a, run_dir, work, result)
    except CouldNotRun as e:
        code = 17
        result["notes"].append(f"could not run: {e}")
    finally:
        shutil.rmtree(work, ignore_errors=True)
    result["outcome"] = code
    (run_dir / "result.json").write_text(json.dumps(result, indent=2, default=str))
    report = render(result)
    (run_dir / "report.md").write_text(report)
    print(report)
    print(f"\n{run_dir / 'report.md'}")
    sys.exit(code)


def run(a, run_dir, work, result):
    lock = open(STATE / "lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise CouldNotRun("another run holds the lock")
    if a.max_audio_minutes is None:
        raise CouldNotRun("no --max-audio-minutes: only the person paying knows what a minute costs")
    config = json.loads(CONFIG.read_text()) if CONFIG.exists() else {}
    if config.get("on_stop"):
        raise CouldNotRun("config.json has an on_stop hook, which `process` would fire on the synthetic "
                          "sessions; remove it to run these")
    recordings = pathlib.Path(os.path.expanduser(config.get("recordings_dir", "~/Recordings")))
    waited = [0]

    wait_while_recording(recordings, waited)
    if a.binary:
        binary = pathlib.Path(a.binary).resolve()
        binary_id = "sha256:" + sha(binary.read_bytes())
    else:
        binary, binary_id = build(run_dir / "build.log")
    cases = generate(work / "cases", a.cases)

    stamp = {"binary": binary_id, "macos": platform.mac_ver()[0], "tests": sha((HERE / "run.py").read_bytes()),
             "config": sha(json.dumps({k: v for k, v in config.items() if k not in IGNORED_KEYS},
                                      sort_keys=True).encode()),
             "cases": {n: c["hash"] for n, c in cases.items()}}
    result["stamp"] = stamp
    whole = not a.cases
    last_pass = STATE / "last-pass.json"
    if a.scheduled and whole and last_pass.exists() and json.loads(last_pass.read_text()) == stamp:
        cases = {CONTROL: cases[CONTROL]}
        whole = False
        result["notes"].append("nothing changed since the last pass of the whole set: the control call alone")
    passes = 3 if a.reference else 1
    minutes = sum(c["seconds"] for c in cases.values()) * passes / 60
    result["audio_minutes"] = round(minutes, 1)
    if minutes > a.max_audio_minutes:
        raise CouldNotRun(f"{minutes:.0f} minutes of audio is over the ceiling of {a.max_audio_minutes:g}")

    ref_file = STATE / "reference.json"
    reference = json.loads(ref_file.read_text()) if ref_file.exists() else {}
    runs = {name: [] for name in cases}
    for n in range(passes):
        for name, case in cases.items():
            wait_while_recording(recordings, waited)
            print(f"{name}{f' (pass {n + 1})' if passes > 1 else ''} …", flush=True)
            started = time.time()
            code, out, session = run_case(binary, case, run_dir / (name + (f"-{n + 1}" if passes > 1 else "")))
            r: dict = {"seconds": round(time.time() - started)}
            r["outcome"], r["why"] = judge_run(code, out, session, case["echo_falls_back"])
            if r["outcome"] in (None, 14):
                t = json.loads((session / "transcript.json").read_text())
                r["scores"] = score(case["utterances"], t["segments"])
                r["counts"] = counts(r["scores"])
                r["key"] = {"tests": stamp["tests"], "config": stamp["config"], "case": case["hash"],
                            "engine": t.get("engine"), "model": t.get("model")}
            runs[name].append(r)

    if a.reference:
        code = set_reference(runs, reference, binary_id, result)
        ref_file.write_text(json.dumps(reference, indent=2))
    else:
        code = judge(runs, reference, result, whole)
    # Anything but a pass forgets the last pass, so that the next scheduled
    # run tries the whole set again rather than the control call alone.
    if code == 10 and whole and set(cases) == set(stamp["cases"]):
        last_pass.write_text(json.dumps(stamp, indent=2))
    elif code != 10:
        last_pass.unlink(missing_ok=True)
    return code


def set_reference(runs, reference, binary_id, result):
    """A case gets a reference from three passes that all scored its transcript
    under the same engine, model, config and tracks; one that did not loses
    the reference it had."""
    worst = 10
    for name, rs in runs.items():
        scored = [r for r in rs if "counts" in r]
        if len(scored) < len(rs) or any(r["key"] != scored[0]["key"] for r in scored):
            reference.pop(name, None)
            why = next((f'pass {i + 1}: {r["why"]}' for i, r in enumerate(rs) if "counts" not in r),
                       "the passes ran under different engines, models, configs or tracks")
            outcome = min((r["outcome"] for r in rs if r["outcome"] in (12, 13)), default=15, key=SEVERITY.index)
            result["cases"][name] = {"outcome": outcome, "why": f"no reference: {why}", "passes": rs}
        else:
            reference[name] = {
                "key": scored[0]["key"], "binary": binary_id, "made": result["started"],
                "median": {c: statistics.median(r["counts"][c] for r in scored) for c in COUNTS},
                "spread": {c: max(r["counts"][c] for r in scored) - min(r["counts"][c] for r in scored)
                           for c in COUNTS}}
            outcome = 14 if any(r["outcome"] == 14 for r in rs) else 10
            result["cases"][name] = {"outcome": outcome, "why": "; ".join(r["why"] for r in rs if r["why"]),
                                     "reference": reference[name], "passes": rs}
        worst = min(worst, result["cases"][name]["outcome"], key=SEVERITY.index)
    return worst


def judge(runs, reference, result, whole):
    worst = 10
    sums = {c: [0, 0, 0] for c in COUNTS}  # now, medians, spreads over the comparable cases
    for name, (r,) in runs.items():
        ref = reference.get(name)
        if "counts" not in r:
            outcome = r["outcome"]
        elif not ref:
            outcome = 16
        elif ref["key"] != r["key"]:
            outcome = 15
            r["why"] = ", ".join(k for k in r["key"] if r["key"][k] != ref["key"].get(k)) + " changed since the reference"
        else:
            worse = [c for c in COUNTS if r["counts"][c] > ref["median"][c] + tolerance(ref, c)]
            for c in COUNTS:
                sums[c][0] += r["counts"][c]
                sums[c][1] += ref["median"][c]
                sums[c][2] += ref["spread"][c]
            outcome = 11 if worse else (r["outcome"] or 10)
            if worse:
                r["why"] = "worse on " + ", ".join(worse)
        result["cases"][name] = {**r, "outcome": outcome, "reference": ref}
        worst = min(worst, outcome, key=SEVERITY.index)
    for c, (now, med, spread) in sums.items():
        if now > med + max(2 * FLOOR[c], spread):
            result["notes"].append(f"worse summed over the cases on {c}: {now} against {med:g} ± {max(2 * FLOOR[c], spread):g}")
            worst = min(worst, 11, key=SEVERITY.index)
    if whole:
        for name in sorted(set(reference) - set(runs)):
            result["notes"].append(f"{name} has a reference but is no longer generated: drop its reference?")
            worst = min(worst, 15, key=SEVERITY.index)
    return worst


def render(result):
    code = result["outcome"]
    s = result.get("stamp", {})
    lines = [f"# amanu live run {result['started']}: {OUTCOMES[code]} ({code})", ""]
    if s:
        lines.append(f"binary {s['binary'][:19]} · macOS {s['macos']} · config {s['config'][:8]} · "
                     f"tests {s['tests'][:8]} · {result.get('audio_minutes', '?')} min of audio")
    lines += [f"- {n}" for n in result["notes"]]
    if result["cases"]:
        lines += ["", "| case | outcome | lost | wrong side | twice | extra words | reference |", "|---|---|---|---|---|---|---|"]
        for name, c in result["cases"].items():
            ref = c.get("reference")
            refs = " · ".join(f"{ref['median'][k]:g}±{tolerance(ref, k):g}" for k in COUNTS) if ref else "none"
            got = [str(c["counts"][k]) if "counts" in c else "–" for k in COUNTS]
            if "passes" in c:
                got = ["/".join(str(r["counts"][k]) if "counts" in r else "–" for r in c["passes"]) for k in COUNTS]
            lines.append(f"| {name} | {OUTCOMES[c['outcome']]} | {' | '.join(got)} | {refs} |")
        for name, c in result["cases"].items():
            detail = [c["why"]] if c.get("why") else []
            for r in c.get("passes", [c]):
                sc = r.get("scores") or {}
                detail += [f"lost: {t}" for t in sc.get("lost", [])]
                detail += [f"wrong side: {t}" for t in sc.get("wrong_side", [])]
                detail += [f"twice: {t}" for t in sc.get("twice", [])]
                if sc.get("extra"):
                    detail.append("extra: " + " ".join(sc["extra"]))
            if detail:
                lines += ["", f"## {name}", ""] + [f"- {d}" for d in dict.fromkeys(detail)]
    return "\n".join(lines)


if __name__ == "__main__":
    main()
