#!/usr/bin/env python3
"""Summarise `xctrace export` of the metal-gpu-intervals table (research tool, gpu-3d-e3-phase3-profile.md).

Reports, for the rows whose process is virgl_render_server (the Neptune/DXMT render process):
  - the window (first start .. last end), in ms,
  - GPU busy time = union of all GPU intervals (all channels) in the window, and its share,
  - per-channel totals (sum of durations, and union per channel),
  - the number of distinct frames seen and the busy time per frame.
Rows of other processes (WindowServer, the desktop) are counted separately.

Usage: analyze_gpu_intervals.py <gpu-intervals.xml>
"""
import re
import sys
import xml.etree.ElementTree as ET
from collections import defaultdict

UNITS = {"ns": 1, "µs": 1e3, "us": 1e3, "ms": 1e6, "s": 1e9}


def parse_duration_text(text):
    m = re.match(r"([\d.]+)\s*(ns|µs|us|ms|s)$", text.strip())
    return float(m.group(1)) * UNITS[m.group(2)] if m else None


def union_length(intervals):
    total = 0
    cur_s = cur_e = None
    for s, e in sorted(intervals):
        if cur_e is None or s > cur_e:
            if cur_e is not None:
                total += cur_e - cur_s
            cur_s, cur_e = s, e
        else:
            cur_e = max(cur_e, e)
    if cur_e is not None:
        total += cur_e - cur_s
    return total


def main():
    path = sys.argv[1]
    values = {}          # id -> text
    rows = []
    for _, el in ET.iterparse(path, events=("end",)):
        if el.get("id") is not None and el.tag != "row":
            values[el.get("id")] = (el.text or "").strip() or el.get("fmt", "")
        if el.tag == "row":
            cells = []
            for c in el:
                if c.tag == "sentinel":
                    continue
                if c.get("ref") is not None:
                    text = values.get(c.get("ref"), "")
                    cells.append((c.tag, text, c.get("fmt", "")))
                else:
                    text = (c.text or "").strip() or c.get("fmt", "")
                    if c.get("id") is not None:
                        values[c.get("id")] = text
                    cells.append((c.tag, text, c.get("fmt", "")))
            rows.append(cells)
            el.clear()
    # Column order of metal-gpu-intervals: start, duration, channel, frame, latency, depth, label, state, ...
    per_proc = defaultdict(list)     # process -> [(start, end, channel)]
    frames = defaultdict(set)
    for cells in rows:
        start = dur = None
        channel = ""
        frame = None
        process = ""
        for tag, text, fmt in cells:
            if tag == "start-time" and start is None:
                start = int(re.sub(r"\D", "", text) or 0) if text.isdigit() is False else int(text)
            elif tag == "duration" and dur is None:
                dur = int(text) if text.isdigit() else parse_duration_text(fmt or text)
            elif tag == "gpu-channel-name" and text:
                channel = text
            elif tag == "gpu-frame-number" and text.isdigit():
                frame = int(text)
            elif tag == "process" and text:
                process = text
        if start is None or dur is None:
            continue
        joined = " ".join(t for _, t, _ in cells)
        pid_match = re.search(r"virgl_render_server \((\d+)\)", joined)
        if pid_match:
            key = "virgl_render_server pid=" + pid_match.group(1)
        else:
            key = process or "other"
        per_proc[key].append((start, start + dur, channel))
        if frame is not None and key.startswith("virgl_render_server"):
            frames[frame].add(start)
    print(f"# {path}")
    everything = [iv for items in per_proc.values() for iv in [(s, e) for s, e, _ in items]]
    if everything:
        w0 = min(s for s, _ in everything)
        w1 = max(e for _, e in everything)
        allbusy = union_length(everything)
        print(f"ALL processes: window_ms={(w1-w0)/1e6:.3f} gpu_busy_union_ms={allbusy/1e6:.3f} "
              f"busy_pct={100.0*allbusy/(w1-w0):.1f}")
    for proc, items in sorted(per_proc.items()):
        ivs = [(s, e) for s, e, _ in items]
        if not ivs:
            continue
        first = min(s for s, _ in ivs)
        last = max(e for _, e in ivs)
        window = last - first
        busy = union_length(ivs)
        print(f"process={proc} rows={len(ivs)} window_ms={window/1e6:.3f} "
              f"gpu_busy_union_ms={busy/1e6:.3f} busy_pct={100.0*busy/window if window else 0:.1f}")
        by_ch = defaultdict(list)
        for s, e, ch in items:
            by_ch[ch or "(none)"].append((s, e))
        for ch, ch_iv in sorted(by_ch.items(), key=lambda kv: -union_length(kv[1])):
            print(f"  channel={ch} rows={len(ch_iv)} union_ms={union_length(ch_iv)/1e6:.3f} "
                  f"sum_ms={sum(e-s for s, e in ch_iv)/1e6:.3f}")
        if proc.startswith("virgl_render_server"):
            print(f"  distinct_frames={len(frames)}")


if __name__ == "__main__":
    main()
