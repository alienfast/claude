#!/usr/bin/env python3
"""Check a spec packet, lift its postable text, and guard an overwrite of the Linear description.

A packet (skills/spec/references/packet-brief.md) is research plus a draft; nothing in it is posted as written. This
script is the one place that knows where the draft and the marked blocks sit, so the sitting never retypes them.

Usage:
  spec-packet.py check <packet>...
      One line per packet: `OK <packet> ...` or `FAILED <packet> ...` with what is missing or flagged. Exit 2 if any failed.
  spec-packet.py extract <packet> [--out <dir>]
      Writes the draft, unwrapped, to <out>/<slug>.md and each `<!-- post:<kind>:<target>:start -->` block to
      <out>/<slug>.<kind>.<target>.md. First line `EXTRACTED <n>`, then one path per line. <out> defaults to the
      packet's directory plus `post/`.
  spec-packet.py original <ID> <draft>
      `MATCH` (exit 0) when the issue's live description equals the draft's quoted `## Original request` block, ignoring
      whitespace; `CHANGED ...` (exit 2) when it does not; `NO-ORIGINAL` (exit 2) when the draft quotes none.

Tested by spec-packet.test.sh, which drives all three subcommands against fixture packets with linear-cli as a PATH shim.
"""
import json
import os
import re
import subprocess
import sys

PACKET_SECTIONS = ["## Brief", "## Root cause or symptom?", "## Why it is this way", "## Worth doing?",
                   "## Assumed about the world outside the repo", "## Decisions", "## Settled without asking", "## Draft",
                   "## Metadata", "## Collisions", "## Research record"]
DRAFT_HEADINGS = ["## Problem", "## Desired Outcome", "## Requirements", "### Must Have", "## Success Criteria",
                  "## Boundaries", "### Out of Scope", "## Original request"]
BUILDS = ("draft", "narrow")
BLOCK = re.compile(r"<!-- post:(comment|description|new-issue):([A-Za-z0-9._-]+):start -->\n(.*?)\n<!-- post:\1:\2:end -->", re.S)
STARTS_BLOCK = re.compile(r"^\s*(#{1,6}\s|[-*+]\s|\d+\.\s|>|\||```|~~~|<!--)")
KEEPS_ALONE = re.compile(r"^\s*(#{1,6}\s|>|\||<!--)")
FENCE = re.compile(r"^\s*(```|~~~)")


def has_heading(text, heading):
    return re.search(rf"^{re.escape(heading)}\s*$", text, re.M) is not None


def unfence(body):
    """A draft or block wrapped in a ````markdown fence (older packets) yields the fence's content."""
    opened = re.match(r"\s*(`{4,})markdown\s*\n", body)
    if not opened:
        return body.strip("\n")
    tick = opened.group(1)
    inner = re.search(rf"^{tick}markdown\s*\n(.*?)\n{tick}\s*$", body, re.M | re.S)
    return (inner.group(1) if inner else body).strip("\n")


def draft_of(text):
    start = re.search(r"^## Draft\s*$", text, re.M)
    end = re.search(r"^## Metadata\s*$", text, re.M)
    if not start or not end or end.start() < start.end():
        return None
    return unfence(text[start.end():end.start()])


def unwrap(body):
    """Join hard-wrapped paragraph and list lines: Linear renders a single newline as a break."""
    out, fenced, joinable = [], False, False
    for line in body.split("\n"):
        if FENCE.match(line):
            fenced = not fenced
            out.append(line)
            joinable = False
        elif fenced or not line.strip() or STARTS_BLOCK.match(line):
            out.append(line)
            joinable = bool(line.strip()) and not fenced and not KEEPS_ALONE.match(line)
        elif joinable:
            out[-1] = out[-1].rstrip() + " " + line.strip()
        else:
            out.append(line)
            joinable = True
    text = "\n".join(out)
    if " ".join(text.split()) != " ".join(body.split()):
        raise ValueError("unwrapping changed more than whitespace")
    return text.rstrip("\n") + "\n"


def disposition_of(text):
    found = re.search(r"^- Disposition:\s*(.*)$", text, re.M)
    return found.group(1).strip() if found else ""


def check(path):
    text = open(path).read()
    problems = [f"no section {s!r}" for s in PACKET_SECTIONS if not has_heading(text, s)]
    disposition = disposition_of(text)
    if not disposition:
        problems.append("no Disposition line")
    draft = draft_of(text)
    boxes = 0
    if draft is None:
        problems.append("no text between '## Draft' and '## Metadata'")
    elif disposition.startswith(BUILDS):
        problems += [f"draft lacks {h!r}" for h in DRAFT_HEADINGS if not has_heading(draft, h)]
        boxes = len(re.findall(r"^- \[ \] ", draft, re.M))
        if not boxes:
            problems.append("draft has no checkbox requirements")
        if re.search(r"^- \[ \] None\.?\s*$", draft, re.M):
            problems.append("a checkbox reads 'None'")
    if draft:
        if "(decided:" in draft:
            problems.append("draft carries a (decided:) marker, which only a person's confirmation adds")
        if re.search(r"deliberately depart", draft, re.I):
            problems.append("draft says it deliberately departs from a convention")
        if re.search(r"\btmp/", draft):
            problems.append("draft cites a tmp/ path")
    decisions = len(re.findall(r"^### D\d+ ", text, re.M))
    blocks = len(BLOCK.findall(text))
    verdict = "FAILED" if problems else "OK"
    tail = "; ".join(problems) if problems else f"disposition={disposition} decisions={decisions} checkboxes={boxes} blocks={blocks}"
    print(f"{verdict} {path} {tail}")
    return not problems


def extract(path, out):
    text = open(path).read()
    slug = os.path.splitext(os.path.basename(path))[0].lower()
    os.makedirs(out, exist_ok=True)
    written = []
    draft = draft_of(text)
    if draft and has_heading(draft, "## Problem"):
        written.append((os.path.join(out, f"{slug}.md"), unwrap(draft)))
    for kind, target, body in BLOCK.findall(text):
        written.append((os.path.join(out, f"{slug}.{kind}.{target.lower()}.md"), unwrap(unfence(body))))
    for target, body in written:
        with open(target, "w") as fh:
            fh.write(body)
    print(f"EXTRACTED {len(written)}")
    for target, _ in written:
        print(target)
    return bool(written)


def original(issue, draft_path):
    text = open(draft_path).read()
    marker = "\n## Original request\n"
    if marker not in text:
        print("NO-ORIGINAL")
        return False
    quoted = text.split(marker, 1)[1]
    lines = [l[2:] if l.startswith("> ") else l[1:] if l.startswith(">") else None for l in quoted.split("\n")]
    wanted = " ".join("\n".join(l for l in lines if l is not None).split())
    got = subprocess.run(["linear-cli", "issues", "get", issue, "-o", "json", "-q", "--no-cache"], capture_output=True, text=True)
    if got.returncode != 0:
        print(f"CHANGED could not read {issue}: {got.stderr.strip()[:200]}")
        return False
    live = (json.loads(got.stdout).get("description") or "").split()
    if " ".join(live) == wanted:
        print("MATCH")
        return True
    old = wanted.split()
    at = next((i for i, (a, b) in enumerate(zip(live, old)) if a != b), min(len(live), len(old)))
    print(f"CHANGED at word {at}: live {' '.join(live[at:at + 10])!r} packet {' '.join(old[at:at + 10])!r}")
    return False


def main(argv):
    if len(argv) >= 2 and argv[0] == "check":
        results = [check(p) for p in argv[1:]]
        return 0 if all(results) else 2
    if len(argv) in (2, 4) and argv[0] == "extract":
        out = argv[3] if len(argv) == 4 and argv[2] == "--out" else os.path.join(os.path.dirname(argv[1]) or ".", "post")
        return 0 if extract(argv[1], out) else 2
    if len(argv) == 3 and argv[0] == "original":
        return 0 if original(argv[1], argv[2]) else 2
    sys.stderr.write(__doc__)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
