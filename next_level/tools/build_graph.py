#!/usr/bin/env python3
"""Knowledge graph of the JATAYU repo. Standard library only.

Scans RTL, testbenches, Python, scripts and docs, then writes:
  graph/graph.json      nodes and edges
  graph/GRAPH_REPORT.md hubs, RTL hierarchy, orphans, and what nothing verifies

Query it with:
  build_graph.py --who systolic_array     what uses this, and what does it use
  build_graph.py --path int8_mac_coprocessor gemv_engine
"""
import argparse
import collections
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "next_level" / "graph"
SKIP = ("third_party/", "cva6/", "next_level/build/", "next_level/graph/")
SV_KEYWORDS = set(
    "if else for case begin end assign always always_ff always_comb always_latch "
    "initial module function task return typedef logic wire reg input output inout "
    "generate genvar while repeat foreach unique priority int import package class".split()
)


def strip_sv_comments(text):
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    return re.sub(r"//[^\n]*", " ", text)


def tracked_files():
    out = subprocess.run(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
        cwd=ROOT, capture_output=True, text=True, check=True,
    ).stdout
    return [f for f in out.splitlines() if not f.startswith(SKIP) and (ROOT / f).is_file()]


class Graph:
    def __init__(self):
        self.nodes = {}
        self.edges = set()

    def node(self, node_id, kind, **attrs):
        self.nodes.setdefault(node_id, {"id": node_id, "kind": kind}).update(attrs)

    def edge(self, src, dst, rel):
        self.edges.add((src, dst, rel))

    def neighbours(self):
        adj = collections.defaultdict(set)
        for src, dst, _ in self.edges:
            adj[src].add(dst)
            adj[dst].add(src)
        return adj


def parse_sv(graph, files):
    """Two passes: collect every module first, so instances are matched against real names."""
    sources, defined = {}, {}
    for path in files:
        text = strip_sv_comments((ROOT / path).read_text(errors="replace"))
        sources[path] = text
        for name in re.findall(r"^\s*module\s+(?:automatic\s+)?(\w+)", text, re.M):
            defined.setdefault(name, []).append(path)
        for name in re.findall(r"^\s*package\s+(\w+)", text, re.M):
            graph.node(f"pkg:{name}", "package", file=path)
            graph.edge(f"file:{path}", f"pkg:{name}", "defines")

    for name, paths in defined.items():
        is_tb = name.startswith("tb_") or all("/tb/" in p or "/ci/" in p for p in paths)
        graph.node(f"mod:{name}", "testbench" if is_tb else "module", files=paths)
        for path in paths:
            graph.edge(f"file:{path}", f"mod:{name}", "defines")

    pattern = re.compile(r"^\s*(\w+)\s*(?:#\s*\(.*?\)\s*)?(\w+)\s*(?:\[[^\]]*\]\s*)?\(", re.M | re.S)
    for path, text in sources.items():
        for chunk in re.finditer(r"^\s*module\s+(?:automatic\s+)?(\w+)(.*?)^\s*endmodule", text, re.M | re.S):
            parent, body = chunk.group(1), chunk.group(2)
            for match in pattern.finditer(body):
                child = match.group(1)
                if child in defined and child not in SV_KEYWORDS and child != parent:
                    graph.edge(f"mod:{parent}", f"mod:{child}", "instantiates")
            for pkg in re.findall(r"\b(\w+_pkg)::", body):
                if f"pkg:{pkg}" in graph.nodes:
                    graph.edge(f"mod:{parent}", f"pkg:{pkg}", "imports")
    return defined


def parse_refs(graph, files, defined):
    """Link scripts and docs to the modules and files they mention by name."""
    basenames = {Path(f).name: f for f in files}
    word = re.compile(r"[A-Za-z_][\w.\-]*")
    for path in files:
        if not path.endswith((".md", ".sh", ".py", ".f", ".tcl", ".yml", ".yaml")):
            continue
        text = (ROOT / path).read_text(errors="replace")
        rel = "documents" if path.endswith(".md") else "uses"
        for token in set(word.findall(text)):
            if token in defined:
                graph.edge(f"file:{path}", f"mod:{token}", rel)
            elif token in basenames and basenames[token] != path:
                graph.edge(f"file:{path}", f"file:{basenames[token]}", rel)


def reachable(graph, start, rel="instantiates"):
    seen, todo = set(), [start]
    while todo:
        cur = todo.pop()
        for src, dst, r in graph.edges:
            if src == cur and r == rel and dst not in seen:
                seen.add(dst)
                todo.append(dst)
    return seen


def write_report(graph):
    mods = sorted(n for n, v in graph.nodes.items() if v["kind"] == "module")
    tbs = sorted(n for n, v in graph.nodes.items() if v["kind"] == "testbench")
    parents = collections.defaultdict(set)
    for src, dst, rel in graph.edges:
        if rel == "instantiates":
            parents[dst].add(src)

    covered = set()
    for tb in tbs:
        covered |= reachable(graph, tb)
    rtl_parents = {m: {p for p in parents[m] if p in mods} for m in mods}
    roots = [m for m in mods if not rtl_parents[m]]
    never = [m for m in mods if not parents[m]]
    untested = [m for m in mods if m not in covered]
    degree = collections.Counter()
    for src, dst, _ in graph.edges:
        degree[src] += 1
        degree[dst] += 1

    def tree(mod, depth=0, seen=()):
        lines = ["  " * depth + "- " + mod.split(":", 1)[1]]
        kids = sorted(d for s, d, r in graph.edges if s == mod and r == "instantiates")
        for kid in kids:
            if kid not in seen:
                lines += tree(kid, depth + 1, seen + (mod,))
        return lines

    strip = lambda name: name.split(":", 1)[1]
    report = [
        "# JATAYU repo graph",
        "",
        "Generated by `next_level/tools/build_graph.py`. Do not edit by hand.",
        "",
        f"{len(graph.nodes)} nodes, {len(graph.edges)} edges, {len(mods)} RTL modules, {len(tbs)} testbenches.",
        "",
        "## RTL modules nothing instantiates",
        "",
        "Not even a testbench reaches these.",
        "",
    ]
    report += [f"- `{strip(m)}` ({', '.join(graph.nodes[m]['files'])})" for m in never] or ["None."]
    report += ["", "## RTL modules no testbench reaches", ""]
    report += [f"- `{strip(m)}`" for m in untested] or ["None."]
    report += ["", "## Hierarchy from each top", ""]
    for root in roots:
        if root not in never:
            report += tree(root)
    report += ["", "## Most connected nodes", ""]
    report += [f"- `{name}`: {count}" for name, count in degree.most_common(15)]
    (OUT / "GRAPH_REPORT.md").write_text("\n".join(report) + "\n")
    return {"modules": len(mods), "testbenches": len(tbs), "uninstantiated": len(never), "unreached": len(untested)}


def load():
    data = json.loads((OUT / "graph.json").read_text())
    graph = Graph()
    graph.nodes = {n["id"]: n for n in data["nodes"]}
    graph.edges = {tuple(e) for e in data["edges"]}
    return graph


def resolve(graph, name):
    hits = [n for n in graph.nodes if n == name or n.split(":", 1)[-1] == name]
    hits = hits or [n for n in graph.nodes if name in n]
    if not hits:
        raise SystemExit(f"no node matches {name}")
    return sorted(hits, key=lambda n: (not n.startswith("mod:"), len(n)))[0]


def query_who(graph, name):
    node = resolve(graph, name)
    print(node, graph.nodes[node].get("files", graph.nodes[node].get("file", "")))
    for src, dst, rel in sorted(graph.edges):
        if dst == node:
            print(f"  <- {rel:13} {src}")
    for src, dst, rel in sorted(graph.edges):
        if src == node:
            print(f"  -> {rel:13} {dst}")


def query_path(graph, first, second):
    start, goal = resolve(graph, first), resolve(graph, second)
    adj = graph.neighbours()
    prev, todo = {start: None}, collections.deque([start])
    while todo:
        cur = todo.popleft()
        if cur == goal:
            hops = []
            while cur:
                hops.append(cur)
                cur = prev[cur]
            print(" -> ".join(reversed(hops)))
            return
        for nxt in adj[cur]:
            if nxt not in prev:
                prev[nxt] = cur
                todo.append(nxt)
    print("no path")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--who")
    parser.add_argument("--path", nargs=2)
    args = parser.parse_args()
    if args.who:
        return query_who(load(), args.who)
    if args.path:
        return query_path(load(), *args.path)

    OUT.mkdir(exist_ok=True)
    graph = Graph()
    files = tracked_files()
    for path in files:
        graph.node(f"file:{path}", "file")
    sv_files = [f for f in files if f.endswith((".sv", ".svh", ".v"))]
    defined = parse_sv(graph, sv_files)
    parse_refs(graph, files, defined)
    (OUT / "graph.json").write_text(json.dumps({
        "nodes": sorted(graph.nodes.values(), key=lambda n: n["id"]),
        "edges": sorted(graph.edges),
    }, indent=0))
    print(write_report(graph))


if __name__ == "__main__":
    main()
