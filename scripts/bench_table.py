#!/usr/bin/env python3
"""Turns mosaico-bench --json output into a Markdown table (stdout)."""
import json
import sys

rows = json.load(open(sys.argv[1]))
print("| Camera | Engine | SR in → out | SR ms (mean / p95) | Filters ms | Post+NV12 ms | Total ms | Max fps | 25 fps? |")
print("|---|---|---|---|---|---|---|---|---|")
for r in rows:
    summary = r["summary"].replace("|", "/")
    engine = r["engine"] + (" ⚠︎ fell back" if r.get("error") else "")
    ok = "✅" if r["fps"] >= 25 else ("≈" if r["fps"] >= 22 else "❌")
    print(f"| {r['camera']} | {engine} | {summary} | {r['srMeanMs']:.1f} / {r['srP95Ms']:.1f} | "
          f"{r['filterMeanMs']:.1f} | {r['postMeanMs']:.1f} | {r['totalMeanMs']:.1f} | {r['fps']:.0f} | {ok} |")
