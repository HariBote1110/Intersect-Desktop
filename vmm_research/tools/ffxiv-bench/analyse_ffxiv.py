#!/usr/bin/env python3
"""Summarise FFXIV: Dawntrail benchmark A/B result directories as a Markdown table.

Usage:
    analyse_ffxiv.py <result-dir> [<result-dir> ...]
"""

from __future__ import annotations

import argparse
import csv
from datetime import datetime
import math
import os
import re
import statistics
import sys
from typing import Any


def read_text_auto(path: str) -> str:
    """Read text file handling UTF-8, UTF-16 LE/BE (with or without BOM), and CP1252."""
    raw = open(path, "rb").read()
    if raw.startswith(b"\xff\xfe") or raw.startswith(b"\xfe\xff"):
        return raw.decode("utf-16", errors="replace")
    if raw.startswith(b"\xef\xbb\xbf"):
        return raw.decode("utf-8-sig", errors="replace")
    if b"\x00" in raw[:256]:
        return raw.decode("utf-16-le", errors="replace")
    return raw.decode("utf-8", errors="replace")


def percentile(sorted_vals: list[float], pct: float) -> float:
    """Return the linear-interpolated percentile (0..100) of a non-empty sorted list."""
    if len(sorted_vals) == 1:
        return sorted_vals[0]
    rank = (pct / 100.0) * (len(sorted_vals) - 1)
    lo = int(math.floor(rank))
    hi = min(lo + 1, len(sorted_vals) - 1)
    frac = rank - lo
    return sorted_vals[lo] + frac * (sorted_vals[hi] - sorted_vals[lo])


GHOST_WINDOWS: list[tuple[str, int, int | None]] = [
    ("K0..K49", 0, 50),
    ("K50..K99", 50, 100),
    ("K100..K149", 100, 150),
    ("K150..K199", 150, 200),
    ("K200..K249", 200, 250),
    ("K250..end", 250, None),
]
LOOP_TS_RE = re.compile(
    r"^\s*(\d{4}/\d{1,2}/\d{1,2})\s+(\d{1,2}):(\d{2}):(\d{2})(?:\.(\d+))?\s+(.*)$"
)


def parse_ini(path: str) -> dict[str, Any]:
    """Extract FFXIV score, average FPS, T0..Tn loading times (s), and [GHOST] FPS stats."""
    if not os.path.isfile(path):
        return {}
    kv: dict[str, str] = {}
    ghost_kv: dict[str, str] = {}
    section = ""
    for line in read_text_auto(path).splitlines():
        line = line.strip()
        if not line or line.startswith(";"):
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip().upper()
            continue
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        kv[k] = v
        if section == "GHOST":
            ghost_kv[k] = v

    loading_times: dict[str, float] = {}
    raw_loading_cnt = kv.get("LOADING_TIMES_COUNT")
    if raw_loading_cnt is not None:
        try:
            loading_cnt = int(raw_loading_cnt)
        except ValueError:
            loading_cnt = 0
        for idx in range(loading_cnt):
            key = f"T{idx}"
            if key in kv:
                try:
                    loading_times[key] = float(kv[key]) / 1000.0
                except ValueError:
                    pass
    else:
        t_keys: list[tuple[int, str]] = []
        for k in kv:
            m = re.fullmatch(r"T(\d+)", k)
            if m:
                t_keys.append((int(m.group(1)), k))
        for _, key in sorted(t_keys):
            try:
                loading_times[key] = float(kv[key]) / 1000.0
            except ValueError:
                pass

    ghost_source = ghost_kv if ghost_kv else kv
    ghost_fps: list[float] = []
    raw_keys_cnt = ghost_source.get("KEYS_COUNT")
    if raw_keys_cnt is not None:
        try:
            keys_cnt = int(raw_keys_cnt)
        except ValueError:
            keys_cnt = 0
        for idx in range(keys_cnt):
            key = f"K{idx}"
            if key in ghost_source:
                try:
                    ghost_fps.append(float(ghost_source[key]))
                except ValueError:
                    pass
    else:
        k_keys: list[tuple[int, str]] = []
        for k in ghost_source:
            m = re.fullmatch(r"K(\d+)", k)
            if m:
                k_keys.append((int(m.group(1)), k))
        for _, key in sorted(k_keys):
            try:
                ghost_fps.append(float(ghost_source[key]))
            except ValueError:
                pass

    ghost_windows: dict[str, float] = {}
    if ghost_fps:
        sorted_ghost = sorted(ghost_fps)
        ghost_mean = statistics.fmean(ghost_fps)
        ghost_median = statistics.median(ghost_fps)
        ghost_p10 = percentile(sorted_ghost, 10.0)
        ghost_min = sorted_ghost[0]
        ghost_max = sorted_ghost[-1]
        for label, start, end in GHOST_WINDOWS:
            window = ghost_fps[start:end]
            if window:
                ghost_windows[label] = statistics.fmean(window)
    else:
        ghost_mean = None
        ghost_median = None
        ghost_p10 = None
        ghost_min = None
        ghost_max = None

    return {
        "score": kv.get("SCORE"),
        "fps_avg": kv.get("SCORE_FPSAVERAGE"),
        "loading_times": loading_times,
        "loading_sum_s": sum(loading_times.values()) if loading_times else None,
        "ghost_fps": ghost_fps,
        "ghost_count": len(ghost_fps) if ghost_fps else None,
        "ghost_mean": ghost_mean,
        "ghost_median": ghost_median,
        "ghost_p10": ghost_p10,
        "ghost_min": ghost_min,
        "ghost_max": ghost_max,
        "ghost_windows": ghost_windows,
        "width": kv.get("SCORE_SCREENWIDTH") or kv.get("SCREENWIDTH_DX11"),
        "height": kv.get("SCORE_SCREENHEIGHT") or kv.get("SCREENHEIGHT_DX11"),
    }


def _parse_loop_timestamp(line: str) -> tuple[datetime, str] | None:
    match = LOOP_TS_RE.match(line)
    if not match:
        return None
    date_part, hour, minute, second, frac, rest = match.groups()
    micro = int((frac or "0").ljust(6, "0")[:6])
    dt = datetime.strptime(f"{date_part} {int(hour):02d}:{minute}:{second}", "%Y/%m/%d %H:%M:%S")
    return dt.replace(microsecond=micro), rest


def parse_loop_log(path: str) -> dict[str, Any]:
    """Extract exact benchmark wall-clock execution duration (`exec ffxiv_dx11.exe` -> `exec done`)."""
    if not os.path.isfile(path):
        return {}
    t_start: datetime | None = None
    t_done: datetime | None = None
    for line in read_text_auto(path).splitlines():
        parsed = _parse_loop_timestamp(line)
        if parsed is None:
            continue
        dt, rest = parsed
        if "exec ffxiv_dx11.exe" in rest:
            t_start = dt
        elif "exec done" in rest:
            t_done = dt
    if t_start is None or t_done is None:
        return {}
    return {"bench_wall_s": (t_done - t_start).total_seconds()}


def _append_float(values: list[float], raw: str | None) -> None:
    if raw is None:
        return
    try:
        val = float(raw)
    except ValueError:
        return
    if not math.isnan(val):
        values.append(val)


def parse_presentmon(path: str) -> dict[str, Any]:
    """Parse PresentMon v2.6 CSV for frame-time distribution and CPU/GPU busy metrics."""
    if not os.path.isfile(path):
        return {}
    frame_times: list[float] = []
    cpu_busy_vals: list[float] = []
    gpu_busy_vals: list[float] = []
    in_present_api_vals: list[float] = []
    ft_col: str | None = None

    with open(path, "r", encoding="utf-8-sig", errors="replace", newline="") as fh:
        reader = csv.DictReader(fh)
        if reader.fieldnames is None:
            return {}
        fields = [f.strip() for f in reader.fieldnames]
        reader.fieldnames = fields
        for candidate in ("FrameTime", "MsBetweenPresents"):
            if candidate in fields:
                ft_col = candidate
                break
        if ft_col is None:
            return {}
        cpu_busy_col: str | None = None
        for candidate in ("MsCPUBusy", "CPUBusy"):
            if candidate in fields:
                cpu_busy_col = candidate
                break
        has_gpu_busy = "MsGPUBusy" in fields
        has_in_present_api = "MsInPresentAPI" in fields

        for row in reader:
            raw_ft = row.get(ft_col)
            if raw_ft is None:
                continue
            try:
                ft = float(raw_ft)
            except ValueError:
                continue
            if ft <= 0.0 or math.isnan(ft):
                continue
            frame_times.append(ft)
            if cpu_busy_col is not None:
                _append_float(cpu_busy_vals, row.get(cpu_busy_col))
            if has_gpu_busy:
                _append_float(gpu_busy_vals, row.get("MsGPUBusy"))
            if has_in_present_api:
                _append_float(in_present_api_vals, row.get("MsInPresentAPI"))

    if not frame_times:
        return {}

    sorted_ft = sorted(frame_times)
    n = len(sorted_ft)
    mean_ft = sum(sorted_ft) / n
    p50 = percentile(sorted_ft, 50.0)
    p95 = percentile(sorted_ft, 95.0)
    p99 = percentile(sorted_ft, 99.0)
    p999 = percentile(sorted_ft, 99.9)
    max_ft = sorted_ft[-1]
    gt_33 = sum(1 for x in sorted_ft if x > 33.3)
    gt_50 = sum(1 for x in sorted_ft if x > 50.0)
    gt_100 = sum(1 for x in sorted_ft if x > 100.0)

    return {
        "ft_col": ft_col,
        "frames": n,
        "avg_fps": 1000.0 / mean_ft,
        "p50_ms": p50,
        "p95_ms": p95,
        "p99_ms": p99,
        "p999_ms": p999,
        "max_ms": max_ft,
        "low_1pct_fps": 1000.0 / p99 if p99 > 0 else 0.0,
        "low_01pct_fps": 1000.0 / p999 if p999 > 0 else 0.0,
        "gt_33_cnt": gt_33,
        "gt_33_pct": 100.0 * gt_33 / n,
        "gt_50_cnt": gt_50,
        "gt_50_pct": 100.0 * gt_50 / n,
        "gt_100_cnt": gt_100,
        "gt_100_pct": 100.0 * gt_100 / n,
        "cpu_busy_mean": statistics.fmean(cpu_busy_vals) if cpu_busy_vals else None,
        "gpu_busy_mean": statistics.fmean(gpu_busy_vals) if gpu_busy_vals else None,
        "in_present_api_mean": (
            statistics.fmean(in_present_api_vals) if in_present_api_vals else None
        ),
    }


def parse_host_cpu(path: str) -> dict[str, Any]:
    """Parse watch_host.py `host-cpu.csv` summary statistics."""
    if not os.path.isfile(path):
        return {}
    secant_cpu: list[float] = []
    secant_cum: list[float] = []
    virgl_cpu: list[float] = []
    virgl_cum: list[float] = []
    virgl_workers: list[int] = []
    virgl_rss: list[int] = []
    ws_cpu: list[float] = []

    with open(path, "r", encoding="utf-8", errors="replace", newline="") as fh:
        reader = csv.DictReader(fh)
        for row in reader:
            try:
                secant_cpu.append(float(row["secant_cpu_pct"]))
                secant_cum.append(float(row["secant_cum_cpu_s"]))
                virgl_cum.append(float(row["virgl_cum_cpu_s"]))
                ws_cpu.append(float(row["windowserver_cpu_pct"]))
                if "virgl_cpu_pct" in row and row["virgl_cpu_pct"] != "":
                    virgl_cpu.append(float(row["virgl_cpu_pct"]))
                if "virgl_worker_count" in row and row["virgl_worker_count"] != "":
                    virgl_workers.append(int(row["virgl_worker_count"]))
                if "virgl_rss_kib" in row and row["virgl_rss_kib"] != "":
                    virgl_rss.append(int(row["virgl_rss_kib"]))
            except (KeyError, ValueError):
                continue

    if not secant_cpu:
        return {}
    return {
        "secant_cpu_mean": statistics.fmean(secant_cpu),
        "secant_cpu_max": max(secant_cpu),
        "secant_cum_max": max(secant_cum),
        "virgl_cpu_mean": statistics.fmean(virgl_cpu) if virgl_cpu else None,
        "virgl_cpu_max": max(virgl_cpu) if virgl_cpu else None,
        "virgl_cum_max": max(virgl_cum),
        "virgl_workers_max": max(virgl_workers) if virgl_workers else None,
        "virgl_rss_max_mib": (max(virgl_rss) / 1024.0) if virgl_rss else None,
        "ws_cpu_mean": statistics.fmean(ws_cpu),
    }


def parse_vmm_log(path: str) -> dict[str, Any]:
    """Extract wall duration, data aborts, virtio-gpu summary counts, and fence latency from vmm.log."""
    if not os.path.isfile(path):
        return {}
    text = open(path, "r", encoding="utf-8", errors="replace").read()
    m_stop = re.search(r"stopped after\s+([\d.]+)\s*s", text)
    m_aborts = re.search(r"data aborts=(\d+)", text)
    m_blob = re.search(r"SET_SCANOUT_BLOB=(\d+)", text)
    m_flush = re.search(r"RESOURCE_FLUSH=(\d+)", text)
    m_fence = re.search(
        r"fence latency n=(\d+)\s+median\s+(\d+)\s+us,\s+p90\s+(\d+)\s+us,\s+max\s+(\d+)\s+us",
        text,
    )
    return {
        "wall_s": float(m_stop.group(1)) if m_stop else None,
        "data_aborts": int(m_aborts.group(1)) if m_aborts else None,
        "set_scanout_blob": int(m_blob.group(1)) if m_blob else None,
        "resource_flush": int(m_flush.group(1)) if m_flush else None,
        "fence_n": int(m_fence.group(1)) if m_fence else None,
        "fence_median_us": int(m_fence.group(2)) if m_fence else None,
        "fence_p90_us": int(m_fence.group(3)) if m_fence else None,
        "fence_max_us": int(m_fence.group(4)) if m_fence else None,
    }


def fmt(val: Any, spec: str = ".2f", suffix: str = "") -> str:
    if val is None:
        return "N/A"
    if isinstance(val, (int, float)):
        return f"{val:{spec}}{suffix}"
    return f"{val}{suffix}"


def _format_ghost_summary(ini: dict[str, Any]) -> str:
    med = ini.get("ghost_median")
    p10 = ini.get("ghost_p10")
    mn = ini.get("ghost_min")
    mx = ini.get("ghost_max")
    if med is None or p10 is None or mn is None or mx is None:
        return "N/A"
    return f"{med:.1f} / {p10:.1f} / {mn:g} / {mx:g}"


def summarise_dir(res_dir: str) -> dict[str, Any]:
    tag = os.path.basename(os.path.normpath(res_dir))
    ffxiv_dir = os.path.join(res_dir, "guest-out", "ffxiv")
    return {
        "tag": tag,
        "ini": parse_ini(os.path.join(ffxiv_dir, "ffxivbenchmarklauncher.ini")),
        "loop": parse_loop_log(os.path.join(ffxiv_dir, "loop.log")),
        "pm": parse_presentmon(os.path.join(ffxiv_dir, "presentmon.csv")),
        "host": parse_host_cpu(os.path.join(res_dir, "host-cpu.csv")),
        "vmm": parse_vmm_log(os.path.join(res_dir, "vmm.log")),
    }


def print_report(summaries: list[dict[str, Any]]) -> None:
    tags = [s["tag"] for s in summaries]
    print("| Metric | " + " | ".join(tags) + " |")
    print("| :--- | " + " | ".join("---:" for _ in tags) + " |")

    def row(label: str, fn) -> None:
        cells = [fn(s) for s in summaries]
        print(f"| {label} | " + " | ".join(cells) + " |")

    row("FFXIV Score", lambda s: fmt(s["ini"].get("score"), "s"))
    row("FFXIV Avg FPS", lambda s: fmt(s["ini"].get("fps_avg"), "s"))
    row("Bench Wall Time (s)", lambda s: fmt(s["loop"].get("bench_wall_s"), ".2f"))
    row("Loading Time Sum (s)", lambda s: fmt(s["ini"].get("loading_sum_s"), ".3f"))
    row("3D Ghost FPS (med / p10 / min / max)", lambda s: _format_ghost_summary(s["ini"]))
    row("3D Ghost FPS mean", lambda s: fmt(s["ini"].get("ghost_mean"), ".2f"))
    row("PresentMon Column", lambda s: fmt(s["pm"].get("ft_col"), "s"))
    row("PresentMon Frames", lambda s: fmt(s["pm"].get("frames"), ",d"))
    row("PresentMon Avg FPS", lambda s: fmt(s["pm"].get("avg_fps"), ".2f"))
    row("1% Low FPS", lambda s: fmt(s["pm"].get("low_1pct_fps"), ".2f"))
    row("0.1% Low FPS", lambda s: fmt(s["pm"].get("low_01pct_fps"), ".2f"))
    row("FrameTime p50 (ms)", lambda s: fmt(s["pm"].get("p50_ms"), ".2f"))
    row("FrameTime p95 (ms)", lambda s: fmt(s["pm"].get("p95_ms"), ".2f"))
    row("FrameTime p99 (ms)", lambda s: fmt(s["pm"].get("p99_ms"), ".2f"))
    row("FrameTime p99.9 (ms)", lambda s: fmt(s["pm"].get("p999_ms"), ".2f"))
    row("FrameTime max (ms)", lambda s: fmt(s["pm"].get("max_ms"), ".2f"))
    row(
        "Frames > 33.3 ms",
        lambda s: (
            f"{s['pm']['gt_33_cnt']:,d} ({s['pm']['gt_33_pct']:.2f}%)"
            if s["pm"]
            else "N/A"
        ),
    )
    row(
        "Frames > 50 ms",
        lambda s: (
            f"{s['pm']['gt_50_cnt']:,d} ({s['pm']['gt_50_pct']:.2f}%)"
            if s["pm"]
            else "N/A"
        ),
    )
    row(
        "Frames > 100 ms",
        lambda s: (
            f"{s['pm']['gt_100_cnt']:,d} ({s['pm']['gt_100_pct']:.2f}%)"
            if s["pm"]
            else "N/A"
        ),
    )
    row("PresentMon CPUBusy mean (ms)", lambda s: fmt(s["pm"].get("cpu_busy_mean"), ".2f"))
    row("PresentMon GPUBusy mean (ms)", lambda s: fmt(s["pm"].get("gpu_busy_mean"), ".2f"))
    row("PresentMon InPresentAPI mean (ms)", lambda s: fmt(s["pm"].get("in_present_api_mean"), ".2f"))
    row("secant %CPU mean", lambda s: fmt(s["host"].get("secant_cpu_mean"), ".1f", "%"))
    row("secant %CPU max", lambda s: fmt(s["host"].get("secant_cpu_max"), ".1f", "%"))
    row("secant cum CPU (s)", lambda s: fmt(s["host"].get("secant_cum_max"), ".2f"))
    row("virgl %CPU mean", lambda s: fmt(s["host"].get("virgl_cpu_mean"), ".1f", "%"))
    row("virgl %CPU max", lambda s: fmt(s["host"].get("virgl_cpu_max"), ".1f", "%"))
    row("virgl cum CPU (s)", lambda s: fmt(s["host"].get("virgl_cum_max"), ".2f"))
    row("virgl workers max", lambda s: fmt(s["host"].get("virgl_workers_max"), "d"))
    row("WindowServer %CPU mean", lambda s: fmt(s["host"].get("ws_cpu_mean"), ".1f", "%"))
    row("VMM wall time (s)", lambda s: fmt(s["vmm"].get("wall_s"), ".2f"))
    row("VMM data aborts", lambda s: fmt(s["vmm"].get("data_aborts"), ",d"))
    row("VMM SET_SCANOUT_BLOB", lambda s: fmt(s["vmm"].get("set_scanout_blob"), ",d"))
    row("VMM RESOURCE_FLUSH", lambda s: fmt(s["vmm"].get("resource_flush"), ",d"))
    row("VMM fence count", lambda s: fmt(s["vmm"].get("fence_n"), ",d"))
    row("VMM fence median (us)", lambda s: fmt(s["vmm"].get("fence_median_us"), ",d"))
    row("VMM fence p90 (us)", lambda s: fmt(s["vmm"].get("fence_p90_us"), ",d"))
    row("VMM fence max (us)", lambda s: fmt(s["vmm"].get("fence_max_us"), ",d"))

    # Print per-run T0..Tn loading times in seconds if any exist.
    all_loading_keys = sorted(
        {k for s in summaries for k in s["ini"].get("loading_times", {}).keys()},
        key=lambda k: (0, int(k[1:])) if re.fullmatch(r"T\d+", k) else (1, k),
    )
    if all_loading_keys:
        print("\n### Loading Time Breakdown (s)\n")
        print("| Key | " + " | ".join(tags) + " |")
        print("| :--- | " + " | ".join("---:" for _ in tags) + " |")
        for key in all_loading_keys:
            cells = [
                fmt(s["ini"].get("loading_times", {}).get(key), ".3f")
                for s in summaries
            ]
            print(f"| {key} | " + " | ".join(cells) + " |")

    # Print 50-second [GHOST] FPS window averages if any exist.
    active_windows = [
        label
        for label, _, _ in GHOST_WINDOWS
        if any(label in s["ini"].get("ghost_windows", {}) for s in summaries)
    ]
    if active_windows:
        print("\n### 3D Ghost FPS 50s Windows\n")
        print("| Window | " + " | ".join(tags) + " |")
        print("| :--- | " + " | ".join("---:" for _ in tags) + " |")
        for label in active_windows:
            cells = [
                fmt(s["ini"].get("ghost_windows", {}).get(label), ".2f")
                for s in summaries
            ]
            print(f"| {label} | " + " | ".join(cells) + " |")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Analyse FFXIV: Dawntrail benchmark result directories."
    )
    parser.add_argument(
        "result_dirs",
        nargs="+",
        help="One or more result directories (e.g. vmm_research/external/ffxiv-bench/results/<tag>)",
    )
    args = parser.parse_args(sys.argv[1:] if argv is None else argv)

    missing = [d for d in args.result_dirs if not os.path.isdir(d)]
    if missing:
        for d in missing:
            print(f"error: result directory not found: {d}", file=sys.stderr)
        return 1

    summaries = [summarise_dir(d) for d in args.result_dirs]
    print_report(summaries)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
