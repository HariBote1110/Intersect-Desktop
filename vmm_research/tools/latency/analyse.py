#!/usr/bin/env python3
"""Summarise a Secant latency trace written with `secant --trace-latency <path>`.

Each line is `<ns>\t<event>\t<detail>`, stamped on CLOCK_UPTIME_RAW.

For every stimulus (each pointer report, and each key press; see
stimulus_events) the script follows two chains, each point being the first
event of its kind after the previous point:

- the flush chain: hidComplete, gpuFlush, captureChanged, present;
- for pointer reports only, the cursor chain: hidComplete, gpuCursor (a
  MOVE_CURSOR), cursorPresent (the overlay placed for a shown cursor).

The window (500 ms by default) and the next stimulus bound each chain. A
stimulus whose chain breaks part way counts towards the earlier segments only.

Usage:
    analyse.py <trace-file> [--window-ms 500]
    analyse.py --selftest
"""
from __future__ import annotations

import argparse
import bisect
import math
import statistics
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from typing import Iterable

STIMULI = ("inputKey", "inputPointer")
# The flush chain after a stimulus, in the order the reaction should appear.
CHAIN = ("hidComplete", "gpuFlush", "captureChanged", "present")
# The cursor chain after a pointer report: (event name, detail or None for any detail).
# 0x0301 is MOVE_CURSOR; cursorPresent detail 1 means the overlay was shown.
CURSOR_CHAIN = (("hidComplete", None), ("gpuCursor", 0x0301), ("cursorPresent", 1))
# (label, index of the start point, index of the end point); index 0 is the stimulus.
SEGMENTS = (
    ("stimulus->hidComplete", 0, 1),
    ("hidComplete->gpuFlush", 1, 2),
    ("gpuFlush->captureChanged", 2, 3),
    ("captureChanged->present", 3, 4),
    ("stimulus->present", 0, 4),
)
CURSOR_SEGMENTS = (
    ("stimulus->hidComplete", 0, 1),
    ("hidComplete->gpuCursor", 1, 2),
    ("gpuCursor->cursorPresent", 2, 3),
    ("stimulus->cursorPresent", 0, 3),
)
COUNTED = ("inputKey", "inputPointer", "hidComplete", "hidNoTD", "gpuTransfer",
           "gpuFlush", "gpuCursor", "captureChanged", "present", "cursorPresent")
DEFAULT_WINDOW_MS = 500.0


@dataclass(frozen=True)
class Event:
    stamp: int
    name: str
    detail: int


@dataclass
class Report:
    duration_s: float = 0.0
    stimuli: Counter = field(default_factory=Counter)
    reached_present: Counter = field(default_factory=Counter)
    # kind -> segment label -> durations in nanoseconds
    segments: dict = field(default_factory=lambda: defaultdict(lambda: defaultdict(list)))
    # pointer reports -> the cursor chain's segment label -> durations in nanoseconds
    cursor_segments: dict = field(default_factory=lambda: defaultdict(list))
    reached_cursor: int = 0
    counts: Counter = field(default_factory=Counter)


def parse_trace(lines: Iterable[str]) -> tuple[list[Event], int]:
    """Parses trace lines. Returns the events in time order and the number of skipped lines."""
    events: list[Event] = []
    skipped = 0
    for line in lines:
        text = line.rstrip("\n")
        if not text:
            continue
        fields = text.split("\t")
        if len(fields) != 3 or not fields[0].isdigit() or not fields[2].lstrip("-").isdigit():
            skipped += 1
            continue
        events.append(Event(int(fields[0]), fields[1], int(fields[2])))
    events.sort(key=lambda event: event.stamp)
    return events, skipped


def stimulus_events(events: list[Event]) -> list[Event]:
    """The events that start a chain: every pointer report, and each key press.

    A keyboard report is recorded for both the press and the release of a usage,
    and both carry the usage code as detail. The two are told apart by tracking
    which usages are held: the first report for a usage that is not held is a
    press, the next report for that usage is its release. A release-all (detail 0)
    clears the held set and is not a press.
    """
    held: set[int] = set()
    stimuli: list[Event] = []
    for event in events:
        if event.name == "inputPointer":
            stimuli.append(event)
        elif event.name == "inputKey" and event.detail != 0:
            if event.detail in held:
                held.discard(event.detail)
            else:
                held.add(event.detail)
                stimuli.append(event)
        elif event.name == "inputKey":
            held.clear()
    return stimuli


def follow(chain: tuple[tuple[str, int | None], ...], start: int, end: int,
           by_name: dict[str, list[int]], by_key: dict[tuple[str, int], list[int]]) -> list[int]:
    """The stamps of a chain's points after `start`, each the first of its kind after the
    point before it and before `end`. Index 0 is `start`; the list stops at the first
    point that does not occur in time."""
    reached = [start]
    for name, detail in chain:
        timestamps = by_name[name] if detail is None else by_key[(name, detail)]
        at = bisect.bisect_left(timestamps, reached[-1])
        if at == len(timestamps) or timestamps[at] >= end:
            break
        reached.append(timestamps[at])
    return reached


def analyse(events: list[Event], window_ns: int) -> Report:
    report = Report()
    report.counts.update(event.name for event in events)
    if len(events) > 1:
        report.duration_s = (events[-1].stamp - events[0].stamp) / 1e9

    by_name: dict[str, list[int]] = defaultdict(list)
    by_key: dict[tuple[str, int], list[int]] = defaultdict(list)
    for event in events:
        by_name[event.name].append(event.stamp)
        by_key[(event.name, event.detail)].append(event.stamp)

    flush_chain = tuple((name, None) for name in CHAIN)
    stimuli = stimulus_events(events)
    for index, stimulus in enumerate(stimuli):
        kind = stimulus.name
        report.stimuli[kind] += 1
        end = stimulus.stamp + window_ns
        if index + 1 < len(stimuli):
            end = min(end, stimuli[index + 1].stamp)

        reached = follow(flush_chain, stimulus.stamp, end, by_name, by_key)
        if len(reached) == len(CHAIN) + 1:
            report.reached_present[kind] += 1
        for label, start, stop in SEGMENTS:
            if len(reached) > stop:
                report.segments[kind][label].append(reached[stop] - reached[start])

        if kind == "inputPointer":
            cursor = follow(CURSOR_CHAIN, stimulus.stamp, end, by_name, by_key)
            if len(cursor) == len(CURSOR_CHAIN) + 1:
                report.reached_cursor += 1
            for label, start, stop in CURSOR_SEGMENTS:
                if len(cursor) > stop:
                    report.cursor_segments[label].append(cursor[stop] - cursor[start])
    return report


def summarise_ms(values_ns: list[int]) -> str:
    """Median and 95th percentile (nearest rank) in milliseconds, or '-' when empty."""
    if not values_ns:
        return "-"
    values = sorted(value / 1e6 for value in values_ns)
    median = statistics.median(values)
    p95 = values[max(0, math.ceil(0.95 * len(values)) - 1)]
    return f"{median:.2f} / {p95:.2f}"


def render(report: Report, skipped: int, window_ms: float) -> str:
    lines = [
        f"Trace: {sum(report.counts.values())} events over {report.duration_s:.2f} s, "
        f"{skipped} malformed line(s) skipped, window {window_ms:g} ms.",
        "",
        "| stimulus | stimuli | reached present | "
        + " | ".join(label for label, _, _ in SEGMENTS) + " |",
        "|---|---|---|" + "---|" * len(SEGMENTS),
    ]
    for kind in STIMULI:
        cells = [summarise_ms(report.segments[kind][label]) for label, _, _ in SEGMENTS]
        lines.append(
            f"| {kind} | {report.stimuli[kind]} | {report.reached_present[kind]} | "
            + " | ".join(cells) + " |"
        )
    lines += [
        "",
        "Cells are median / p95 in milliseconds.",
        "",
        "Pointer to cursor overlay (inputPointer stimuli only):",
        "",
        "| stimulus | stimuli | reached cursorPresent | "
        + " | ".join(label for label, _, _ in CURSOR_SEGMENTS) + " |",
        "|---|---|---|" + "---|" * len(CURSOR_SEGMENTS),
        f"| inputPointer | {report.stimuli['inputPointer']} | {report.reached_cursor} | "
        + " | ".join(summarise_ms(report.cursor_segments[label]) for label, _, _ in CURSOR_SEGMENTS)
        + " |",
        "",
        "Cells are median / p95 in milliseconds.",
        "",
        "| event | count | per second |",
        "|---|---|---|",
    ]
    for name in COUNTED:
        rate = report.counts[name] / report.duration_s if report.duration_s > 0 else 0.0
        lines.append(f"| {name} | {report.counts[name]} | {rate:.2f} |")
    return "\n".join(lines)


def selftest() -> None:
    """Builds a synthetic trace whose delays are known, then checks what the analysis computes.

    The expected medians are taken from the generated delays, so the check does not
    depend on hard-coded numbers.
    """
    def check(condition: bool, message: str) -> None:
        if not condition:
            raise AssertionError(message)

    base = 1_000_000_000
    period = 100_000_000
    lines: list[str] = []
    generated: dict[str, dict[str, list[int]]] = defaultdict(lambda: defaultdict(list))
    cursor_generated: dict[str, list[int]] = defaultdict(list)
    stimulus_counts: Counter = Counter()
    move_count = 0
    last_stamp = base

    for index in range(40):
        start = base + index * period
        kind = "inputKey" if index % 2 == 0 else "inputPointer"
        d_hid = (1 + index % 5) * 1_000_000
        d_flush = (2 + index % 3) * 1_000_000
        d_capture = (3 + index % 7) * 1_000_000
        d_present = (1 + index % 4) * 500_000
        t_hid = start + d_hid
        t_flush = t_hid + d_flush
        t_capture = t_flush + d_capture
        t_present = t_capture + d_present
        lines.append(f"{start}\t{kind}\t4")
        if kind == "inputKey":
            # The release of that press: same usage, not a stimulus.
            lines.append(f"{start + 500_000}\tinputKey\t4")
        lines += [
            f"{t_hid}\thidComplete\t1",
            f"{t_flush}\tgpuFlush\t307200",
            f"{t_capture}\tcaptureChanged\t12",
            f"{t_present}\tpresent\t0",
        ]
        stimulus_counts[kind] += 1
        generated[kind]["stimulus->hidComplete"].append(d_hid)
        generated[kind]["hidComplete->gpuFlush"].append(d_flush)
        generated[kind]["gpuFlush->captureChanged"].append(d_capture)
        generated[kind]["captureChanged->present"].append(d_present)
        generated[kind]["stimulus->present"].append(d_hid + d_flush + d_capture + d_present)
        if kind == "inputPointer":
            # The guest's MOVE_CURSOR follows the report, then the overlay is placed.
            # An UPDATE_CURSOR (0x0300) and a hidden cursor must not count in this chain.
            d_move = (1 + index % 3) * 250_000
            d_shown = (1 + index % 2) * 400_000
            t_move = t_hid + d_move
            t_shown = t_move + d_shown
            lines += [f"{t_move}\tgpuCursor\t769", f"{t_shown}\tcursorPresent\t1",
                      f"{t_hid + 1000}\tgpuCursor\t768", f"{t_hid + 2000}\tcursorPresent\t0"]
            move_count += 1
            cursor_generated["stimulus->hidComplete"].append(d_hid)
            cursor_generated["hidComplete->gpuCursor"].append(d_move)
            cursor_generated["gpuCursor->cursorPresent"].append(d_shown)
            cursor_generated["stimulus->cursorPresent"].append(d_hid + d_move + d_shown)
        last_stamp = t_present

    # A lone stimulus with no reaction, then noise events that must only be counted.
    lone = base + 40 * period
    lines.append(f"{lone}\tinputKey\t4")
    stimulus_counts["inputKey"] += 1
    lines += [f"{lone + 1000}\thidNoTD\t0", f"{lone + 2000}\tgpuCursor\t768", f"{lone + 3000}\tgpuCursor\t769"]
    lines.append("not a trace line")
    last_stamp = lone + 3000

    events, skipped = parse_trace(lines)
    check(skipped == 1, f"expected 1 skipped line, got {skipped}")
    check(len(events) == len(lines) - 1, "parser dropped valid lines")
    check([e.stamp for e in events] == sorted(e.stamp for e in events), "events not in time order")

    report = analyse(events, window_ns=int(DEFAULT_WINDOW_MS * 1_000_000))
    for kind in STIMULI:
        check(report.stimuli[kind] == stimulus_counts[kind],
              f"{kind}: stimuli {report.stimuli[kind]} != {stimulus_counts[kind]}")
        check(report.reached_present[kind] == stimulus_counts[kind] - (1 if kind == "inputKey" else 0),
              f"{kind}: reached present count wrong")
        for label, _, _ in SEGMENTS:
            values = report.segments[kind][label]
            expected = generated[kind][label]
            if not expected:
                continue
            got_median = statistics.median(v / 1e6 for v in values)
            want_median = statistics.median(v / 1e6 for v in expected)
            check(abs(got_median - want_median) < 1e-9,
                  f"{kind} {label}: median {got_median} != {want_median}")

    check(report.reached_cursor == move_count, f"cursor chain reached {report.reached_cursor} != {move_count}")
    for label, _, _ in CURSOR_SEGMENTS:
        got_median = statistics.median(v / 1e6 for v in report.cursor_segments[label])
        want_median = statistics.median(v / 1e6 for v in cursor_generated[label])
        check(abs(got_median - want_median) < 1e-9,
              f"cursor {label}: median {got_median} != {want_median}")

    check(report.counts["hidNoTD"] == 1, "hidNoTD count wrong")
    check(report.counts["gpuCursor"] == 2 + move_count * 2, "gpuCursor count wrong")
    check(report.counts["cursorPresent"] == move_count * 2, "cursorPresent count wrong")
    expected_rate = report.counts["gpuFlush"] / ((last_stamp - base) / 1e9)
    check(abs(expected_rate - report.counts["gpuFlush"] / report.duration_s) < 1e-9,
          "gpuFlush rate wrong")

    # Press and release both carry the usage. Win+R, then a release-all, then the same
    # usage pressed again: only the four presses may start a chain.
    keys = [(1_000, 227), (2_000, 21), (3_000, 21), (4_000, 227),
            (5_000, 4), (6_000, 0), (7_000, 4)]
    key_events, _ = parse_trace(f"{stamp}\tinputKey\t{usage}" for stamp, usage in keys)
    presses = stimulus_events(key_events)
    check([event.detail for event in presses] == [227, 21, 4, 4],
          f"press/release split wrong: {[event.detail for event in presses]}")
    check(analyse(key_events, window_ns=int(DEFAULT_WINDOW_MS * 1_000_000)).stimuli["inputKey"] == 4,
          "releases counted as stimuli")

    table = render(report, skipped, DEFAULT_WINDOW_MS)
    check("| inputKey |" in table and "| inputPointer |" in table, "table lacks stimulus rows")
    check("Pointer to cursor overlay" in table, "table lacks the cursor chain")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Summarise a Secant latency trace.")
    parser.add_argument("trace", nargs="?", help="trace file written with --trace-latency")
    parser.add_argument("--window-ms", type=float, default=DEFAULT_WINDOW_MS,
                        help="how long after a stimulus its reaction may appear (default 500)")
    parser.add_argument("--selftest", action="store_true", help="run the built-in checks and exit")
    args = parser.parse_args(argv)

    if args.selftest:
        selftest()
        print("selftest: OK")
        return 0
    if not args.trace:
        parser.error("a trace file is required (or --selftest)")

    with open(args.trace, encoding="utf-8") as handle:
        events, skipped = parse_trace(handle)
    if skipped:
        print(f"warning: {skipped} malformed line(s) skipped", file=sys.stderr)
    report = analyse(events, window_ns=int(args.window_ms * 1_000_000))
    print(render(report, skipped, args.window_ms))
    return 0


if __name__ == "__main__":
    sys.exit(main())
