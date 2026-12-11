#!/usr/bin/env python3
"""Checks for infra/pod/agent_loop.sh. Run from the repo root.

loop_checks.py pick [skip-ids]
    Next feature: the in_progress one, else the first eligible one in harness order.
    Prints "<id>\\t<status>\\t<requires_human_review 0|1>\\t<name>", or nothing.
loop_checks.py limit <session log> <default minutes>
    Did the `claude -p --output-format json` session end on a usage limit? Prints nothing (no),
    "weekly", or the seconds to sleep before retrying.
loop_checks.py review <base rev> <protected path regex>
    What the commits since <base rev> changed that an unattended session must not, one line each,
    exit 3 if any: protected paths, feature definitions (fields other than status, evidence and
    notes), human-review features turned passing. Also lists new files over 5 MB (no exit code).
loop_checks.py self-test
"""

import json
import os
import re
import subprocess
import sys
import time
from datetime import UTC, datetime, timedelta
from zoneinfo import ZoneInfo

AGENT_FIELDS = {"status", "evidence", "notes"}  # what harness.py itself writes on a feature
BIG_FILE = 5 * 2**20
LIMIT_RE = re.compile(r"usage limit|limit reached|hit your .{0,20}limit|limit.{0,40}resets?", re.I)
RESET_RE = re.compile(
    r"resets?\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*([ap]m)(?:\s*\(([^)]+)\))?", re.I
)


def pick(skip: set[str]) -> str:
    sys.path.insert(0, "scripts")
    from harness import eligible, load  # the loop runs the repo's own harness rules

    data = load()
    active = [f for f in data["features"] if f["status"] == "in_progress"]
    for f in active + eligible(data):
        if f["id"] not in skip:
            human = "1" if f.get("requires_human_review") else "0"
            return "\t".join([f["id"], f["status"], human, f["name"]])
    return ""


def limit(log: str, default_min: int, now: datetime | None = None) -> str:
    now = now or datetime.now(UTC)
    msg = None
    # --output-format json: the result is the last JSON line
    for line in reversed(log.splitlines()):
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if isinstance(r, dict) and r.get("type") == "result":
            text = r.get("result") or ""
            # ponytail: the CLI's limit reply is short; a long non-error reply is the agent's own summary,
            # which may well mention a limit. Trust is_error alone once the limit reply format is confirmed.
            msg = text if r.get("is_error") or len(text) < 300 else ""
            break
    if msg is None:  # no result object: the CLI died early, so look at its last words
        msg = "\n".join(log.splitlines()[-5:])
    if not LIMIT_RE.search(msg):
        return ""
    if re.search(r"weekly", msg, re.I):
        return "weekly"
    target = None
    # older CLIs: "Claude AI usage limit reached|<unix time>"
    if m := re.search(r"\|(\d{10})\b", msg):
        target = datetime.fromtimestamp(int(m.group(1)), UTC)
    elif m := RESET_RE.search(msg):  # "resets 3am (Asia/Ho_Chi_Minh)"; no zone → pod TZ
        try:
            tz = ZoneInfo(m.group(4)) if m.group(4) else None
        except (KeyError, ValueError):  # ZoneInfoNotFoundError is a KeyError
            tz = None
        local = now.astimezone(tz)
        hour = int(m.group(1)) % 12 + (12 if m.group(3).lower() == "pm" else 0)
        target = local.replace(hour=hour, minute=int(m.group(2) or 0), second=0, microsecond=0)
        if target <= local:
            target += timedelta(days=1)
    secs = (target - now).total_seconds() + 120 if target else default_min * 60
    return str(int(min(max(secs, 60), 6 * 3600)))


def git(*args: str) -> str:
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def review(base: str, protected: str) -> tuple[list[str], list[str]]:
    problems = [
        f"protected file changed: {p}"
        for p in git("diff", "--name-only", "-z", base, "HEAD").split("\0")
        if p and protected and re.search(protected, p)
    ]
    old, new = (
        {f["id"]: f for f in json.loads(git("show", f"{rev}:feature_list.json"))["features"]}
        for rev in (base, "HEAD")
    )
    for fid in sorted(old.keys() | new.keys()):
        o, n = old.get(fid, {}), new.get(fid, {})
        if {k: v for k, v in o.items() if k not in AGENT_FIELDS} != {
            k: v for k, v in n.items() if k not in AGENT_FIELDS
        }:
            problems.append(f"feature definition changed: {fid}")
        human = o.get("requires_human_review") or n.get("requires_human_review")
        if human and n.get("status") == "passing" and o.get("status") != "passing":
            problems.append(f"human-review feature turned passing with nobody here: {fid}")
    sizes = {}  # path → bytes, from "<mode> blob <sha> <size>\t<path>"
    for entry in git("ls-tree", "-r", "-l", "-z", "HEAD").split("\0"):
        if entry:
            meta, path = entry.split("\t", 1)
            sizes[path] = int(meta.split()[3]) if meta.split()[3] != "-" else 0
    notes = [
        f"big file added ({sizes[p] // 2**20} MB): {p}"
        for p in git("diff", "--name-only", "-z", "--diff-filter=A", base, "HEAD").split("\0")
        if sizes.get(p, 0) > BIG_FILE
    ]
    return problems, notes


def self_test() -> None:
    os.environ["TZ"] = "UTC"  # like the pod: a reset time without a zone is read as UTC
    time.tzset()
    now = datetime(2026, 12, 4, 20, 0, tzinfo=UTC)  # 03:00 on Dec 5 in Ho Chi Minh City (UTC+7)

    def result(text: str, is_error: bool = True) -> str:
        return "noise\n" + json.dumps({"type": "result", "is_error": is_error, "result": text})

    summary = "Done. feat-012 blocked: Hugging Face rate-limited, usage limit reached on HF. " * 5
    assert limit(result(summary, is_error=False), 60, now) == ""
    assert limit(result("Implemented feat-014.", is_error=False), 60, now) == ""
    tz_reset = "You've hit your limit · resets 5am (Asia/Ho_Chi_Minh)"
    assert limit(result(tz_reset), 60, now) == str(2 * 3600 + 120)  # 05:00 ICT = 22:00 UTC
    assert limit(result("You've hit your limit · resets 9pm"), 60, now) == str(3600 + 120)
    assert limit(result("You've hit your weekly limit · resets Dec 8"), 60, now) == "weekly"
    epoch = int(now.timestamp()) + 600
    assert limit(result(f"Claude AI usage limit reached|{epoch}"), 60, now) == "720"
    assert limit(result("Usage limit reached."), 60, now) == "3600"  # no reset time: the default
    assert limit("Error: usage limit reached\n", 60, now) == "3600"  # died before the JSON result
    assert limit("", 60, now) == ""


def main() -> int:
    cmd, args = (sys.argv[1], sys.argv[2:]) if len(sys.argv) > 1 else ("", [])
    if cmd == "pick":
        print(pick({s for s in (args[0] if args else "").split(",") if s}))
    elif cmd == "limit":
        with open(args[0], encoding="utf-8", errors="replace") as fh:
            print(limit(fh.read(), int(args[1])))
    elif cmd == "review":
        problems, notes = review(args[0], args[1])
        print("\n".join(problems + notes))
        return 3 if problems else 0
    elif cmd == "self-test":
        self_test()
        print("loop_checks self-test: ok")
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
