#!/usr/bin/env python3
"""Organise the Graphify Obsidian export and build the subject pages.

Run from the repo root after `graphify export obsidian --dir VAULT`:
  PYTHONPATH=next_level/tools python3 next_level/tools/obsidian_sync.py VAULT
Writes Graph/, Subjects/, Subject Correlation.md and Claims vs Measurements.md.
"""
import collections
import json
import math
import re
import sys
from pathlib import Path

from subject_map import SUBJECTS

vault = Path(sys.argv[1]).expanduser()
graph = json.load(open("graphify-out/graph.json"))
nodes = {n["id"]: n for n in graph["nodes"]}
# Subjects are pinned per node, because `graphify update` renumbers communities.
# New nodes take the most common subject among their neighbours.
pin_path = Path("next_level/tools/node_subjects.json")
subject = json.load(open(pin_path))
subject = {i: s for i, s in subject.items() if i in nodes}
for _ in range(3):
    votes = collections.defaultdict(collections.Counter)
    for e in graph["links"]:
        for x, y in ((e["source"], e["target"]), (e["target"], e["source"])):
            if x not in subject and y in subject:
                votes[x][subject[y]] += 1
    for i, v in votes.items():
        subject[i] = v.most_common(1)[0][0]
for i in nodes:
    subject.setdefault(i, "Tooling and Build")
json.dump(subject, open(pin_path, "w"), indent=0, sort_keys=True)
slug = lambda s: s.replace(" ", "_")
ORDER = list(SUBJECTS)

# Move the flat export into Graph/ and tag every note with its subject.
(vault / "Graph").mkdir(exist_ok=True)
for f in list(vault.glob("*.md")):
    if f.name in ("Home.md", "Subject Correlation.md", "Claims vs Measurements.md"):
        continue
    f.rename(vault / "Graph" / f.name)
by_note = {(n["label"], n.get("source_file") or ""): subject[i] for i, n in nodes.items()}
for f in (vault / "Graph").glob("*.md"):
    text = f.read_text()
    title = re.search(r"^# (.*)$", text, re.M)
    source = re.search(r'^source_file: "(.*)"$', text, re.M)
    key = (title[1] if title else "", source[1] if source else "")
    if key in by_note and "subject/" not in text:
        f.write_text(text.replace("tags:\n", f"tags:\n  - subject/{slug(by_note[key])}\n", 1))
canvas = vault / "graph.canvas"
if canvas.exists():
    c = json.load(open(canvas))
    for n in c["nodes"]:
        if n.get("file") and not n["file"].startswith("Graph/"):
            n["file"] = "Graph/" + n["file"]
    json.dump(c, open(canvas, "w"))

# Colour Obsidian's graph view by subject.
colors = [0x2a78d6, 0xe8743b, 0x2e9e6b, 0x8a5cd6, 0xd64a8a, 0xc99a1e, 0x1f9fb5, 0x8a8a84]
cfg_path = vault / ".obsidian" / "graph.json"
cfg = json.load(open(cfg_path))
cfg["colorGroups"] = [{"query": f"tag:#subject/{slug(s)}", "color": {"a": 1, "rgb": c}}
                      for s, c in zip(ORDER, colors)]
json.dump(cfg, open(cfg_path, "w"), indent=2)

# Link strength between subjects: edges(a,b) / sqrt(edges touching a * edges touching b).
pair, touching = collections.Counter(), collections.Counter()
for e in graph["links"]:
    a, b = subject.get(e["source"]), subject.get(e["target"])
    if not a or not b:
        continue
    touching[a] += 1
    if a != b:
        touching[b] += 1
        pair[tuple(sorted((a, b)))] += 1
strength = lambda a, b: pair[tuple(sorted((a, b)))] / math.sqrt(touching[a] * touching[b])
top = max(strength(a, b) for a in ORDER for b in ORDER if a != b)
RAMP = ["#cde2fb", "#9ec5f4", "#6da7ec", "#3987e5", "#256abf", "#184f95", "#0d366b"]


def heatmap():
    cell, left, head = 76, 196, 150
    w, h = left + cell * len(ORDER) + 150, head + cell * len(ORDER) + 16
    o = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}" '
         'font-family="sans-serif" font-size="14">', f'<rect width="{w}" height="{h}" fill="#fcfcfb"/>']
    for i, s in enumerate(ORDER):
        o.append(f'<text x="{left-10}" y="{head+cell*i+cell/2+5}" text-anchor="end" fill="#1a1a19">{s}</text>')
        x, y = left + cell * i + cell / 2 + 5, head - 10
        o.append(f'<text x="{x}" y="{y}" transform="rotate(-40 {x} {y})" fill="#1a1a19">{s}</text>')
        for j, t in enumerate(ORDER):
            x, y = left + cell * j, head + cell * i
            if i == j:
                o.append(f'<rect x="{x+1}" y="{y+1}" width="{cell-2}" height="{cell-2}" fill="#ecece9"/>')
                continue
            v = strength(s, t)
            k = min(int(v / top * len(RAMP)), len(RAMP) - 1)
            ink = "#ffffff" if k >= 3 else "#1a1a19"
            o.append(f'<rect x="{x+1}" y="{y+1}" width="{cell-2}" height="{cell-2}" rx="4" fill="{RAMP[k]}"/>')
            o.append(f'<text x="{x+cell/2}" y="{y+cell/2+5}" text-anchor="middle" fill="{ink}">{v:.3f}</text>')
    o.append("</svg>")
    return "\n".join(o)


(vault / "Attachments").mkdir(exist_ok=True)
(vault / "Attachments" / "subject_correlation.svg").write_text(heatmap())
ranked = sorted(pair.items(), key=lambda kv: -strength(*kv[0]))
ids = {s: f"S{i}" for i, s in enumerate(ORDER)}
md = ["# Subject Correlation", "",
      "How strongly the JATAYU subjects connect in the knowledge graph. Darker means more links.", "",
      "![[subject_correlation.svg]]", "",
      "**How to read it:** strength is links between two subjects divided by the square root of "
      "each subject's total links, so large subjects don't win by size. It measures how connected "
      "two subjects are in this repo. It is not a statistical correlation.", "",
      "## Strongest links", "", "| Subjects | Links | Strength |", "|---|---:|---:|"]
md += [f"| [[{a}]] and [[{b}]] | {n} | {strength(a, b):.3f} |" for (a, b), n in ranked]
md += ["", "## Link map (top 10)", "", "```mermaid", "graph LR"]
md += [f'  {ids[s]}["{s}"]' for s in ORDER]
md += [f"  {ids[a]} ---|{n}| {ids[b]}" for (a, b), n in ranked[:10]]
md += ["```", ""]
(vault / "Subject Correlation.md").write_text("\n".join(md))

# One hub note per subject, so Obsidian's graph shows subjects as centres.
(vault / "Subjects").mkdir(exist_ok=True)
for s in ORDER:
    concepts = sorted(n["label"] for i, n in nodes.items()
                      if subject[i] == s and n.get("file_type") == "concept")
    body = [f"# {s}", "", f"#subject/{slug(s)}", "", "## Connected subjects", ""]
    body += [f"- [[{b if a == s else a}]]: {strength(a, b):.3f}" for (a, b), _ in ranked if s in (a, b)]
    body += ["", "## Concepts", ""] + [f"- [[{c}]]" for c in concepts]
    (vault / "Subjects" / f"{s}.md").write_text("\n".join(body) + "\n")

# Every claim pair the document extraction flagged as conflicting.
rows = ["# Claims vs Measurements", "",
        "Pairs flagged as conflicting during document extraction. An EXTRACTED pair states the "
        "conflict in the documents, an INFERRED pair was judged from them, and AMBIGUOUS needs a "
        "human check.", "", "| Statement | Conflicts with | Confidence | Source |", "|---|---|---|---|"]
for e in sorted((e for e in graph["links"] if e["relation"] == "contradicts"),
                key=lambda e: e.get("source_file", "")):
    a, b = nodes[e["source"]]["label"], nodes[e["target"]]["label"]
    rows.append(f"| [[{a}]] | [[{b}]] | {e.get('confidence','')} | `{e.get('source_file','')}` |")
(vault / "Claims vs Measurements.md").write_text("\n".join(rows).replace("|]]", "]]") + "\n")
print(len(rows) - 6, "claim pairs;", "; ".join(f"{a}/{b} {strength(a,b):.3f}" for (a, b), _ in ranked[:5]))
print({s: touching[s] for s in ORDER})
