#!/usr/bin/env python3
"""Measure what the client really showed, from a video of its screen.

lumen-motion-test.command draws a barcode at the bottom of every frame: a white start cell, a 14 bit
frame counter, a CRC-8 of that counter and a black end cell. Record the iPad while it streams the
motion test (screen recording, or a slow-motion camera video), then:

    python3 lumen_frame_check.py recording.mov [--fps 120] [--crop X:Y:W:H]

It reports the frames the client showed per second, the frames it never showed, the spread of the
time between new frames (p50/p95/p99/max) and the freezes. Needs ffmpeg and ffprobe
(brew install ffmpeg). The method follows LewisOrton/remote-desktop-benchmark (MIT).
"""

import argparse
import math
import shutil
import subprocess
import sys

CELLS = 24  # keep in step with lumen-motion-test.command
BAND = 0.06
COUNTER_BITS = 14
MOD = 1 << COUNTER_BITS
CELL_PX = 8  # each cell is scaled to an 8x8 block before sampling
FREEZE_MS = 200


def crc8(data):
    """CRC-8, polynomial 0x07, initial value 0: the same as the Swift generator."""
    crc = 0
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


def encode_cells(counter):
    """Cell colours for one frame, True is white. Used by the tests and mirrors the generator."""
    counter %= MOD
    crc = crc8([counter >> 8, counter & 0xFF])
    bits = [bool(counter >> i & 1) for i in range(COUNTER_BITS - 1, -1, -1)]
    bits += [bool(crc >> i & 1) for i in range(7, -1, -1)]
    return [True] + bits + [False]


def decode_cells(levels):
    """Counter from the mean grey level of each cell, or None when unreadable or the CRC fails."""
    white, black = levels[0], levels[-1]
    if white - black < 48:
        return None
    threshold = (white + black) / 2
    bits = [level > threshold for level in levels[1:-1]]
    counter = int("".join("1" if b else "0" for b in bits[:COUNTER_BITS]), 2)
    crc = int("".join("1" if b else "0" for b in bits[COUNTER_BITS:]), 2)
    return counter if crc8([counter >> 8, counter & 0xFF]) == crc else None


def cell_levels(gray, width):
    """Mean of the centre 4x4 pixels of each 8x8 cell, from one gray frame of 8 rows."""
    levels = []
    for cell in range(CELLS):
        x0 = cell * CELL_PX + 2
        total = sum(gray[row * width + x] for row in range(2, 6) for x in range(x0, x0 + 4))
        levels.append(total / 16)
    return levels


def _older(counter, than):
    """True when counter is not after `than` on the wrapping counter."""
    step = (counter - than) % MOD
    return step == 0 or step >= MOD // 2


def _confirmed(decoded, i, counter, last_raw):
    """True unless the next sample that is newer than the last frame shown is behind this counter."""
    for _, nxt in decoded[i + 1:]:
        if last_raw is None or not _older(nxt, last_raw):
            return (nxt - counter) % MOD < MOD // 2
    return True


def new_frames(samples):
    """(time, unwrapped counter) of each frame the first time it appears.

    A repeat or an older counter is skipped. A new counter counts only if the next newer sample is not
    behind it: a misread that passed the CRC by chance would otherwise jump ahead and hide the real
    frames after it.
    """
    decoded = [(t, c) for t, c in samples if c is not None]
    out = []
    last_raw = None
    for i, (t, c) in enumerate(decoded):
        if last_raw is not None and _older(c, last_raw):
            continue
        if not _confirmed(decoded, i, c, last_raw):
            continue
        out.append((t, c if last_raw is None else out[-1][1] + (c - last_raw) % MOD))
        last_raw = c
    return out


def percentile(sorted_values, percent):
    """Nearest-rank percentile, like stat_trackers::percentile in Lumen."""
    if not sorted_values:
        return 0.0
    rank = math.ceil(percent / 100 * len(sorted_values))
    return sorted_values[min(max(rank, 1), len(sorted_values)) - 1]


def analyze(samples, stream_fps):
    """Statistics from (time in seconds, counter or None) for every video frame, in order."""
    frames = new_frames(samples)
    result = {"samples": len(samples), "unreadable": sum(1 for _, c in samples if c is None), "shown": len(frames)}
    if len(samples) > 1 and samples[-1][0] > samples[0][0]:
        result["recording_fps"] = (len(samples) - 1) / (samples[-1][0] - samples[0][0])
    if len(frames) < 2:
        return result
    expected = frames[-1][1] - frames[0][1] + 1
    intervals = sorted((b[0] - a[0]) * 1000 for a, b in zip(frames, frames[1:]))
    freezes = [v for v in intervals if v > FREEZE_MS]
    late_ms = 1.5 * 1000 / stream_fps
    # Intervals come in whole recording frames: one landing exactly on the threshold is not late.
    late_cut = late_ms + 0.5 * 1000 / result["recording_fps"] if "recording_fps" in result else late_ms
    result.update({
        "expected": expected,
        "dropped": expected - len(frames),
        "drop_percent": 100 * (expected - len(frames)) / expected,
        "delivered_fps": (len(frames) - 1) / (frames[-1][0] - frames[0][0]),
        "p50": percentile(intervals, 50),
        "p95": percentile(intervals, 95),
        "p99": percentile(intervals, 99),
        "max": intervals[-1],
        "late": sum(1 for v in intervals if v > late_cut),
        "late_ms": late_ms,
        "freezes": len(freezes),
        "freeze_ms": sum(freezes),
    })
    return result


def read_video(path, crop):
    """(time, counter or None) for every frame of the video, decoded with ffprobe and ffmpeg."""
    times = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=best_effort_timestamp_time",
         "-of", "csv=p=0", path],
        check=True, capture_output=True, text=True).stdout.split()
    times = [line.split(",")[0] for line in times]
    x, y, w, h = crop.split(":")
    width = CELLS * CELL_PX
    band = f"crop=({w}):({h})*{BAND}:({x}):({y})+({h})*{1 - BAND},scale={width}:{CELL_PX}:flags=area,format=gray"
    raw = subprocess.run(
        ["ffmpeg", "-v", "error", "-i", path, "-map", "0:v:0", "-fps_mode", "passthrough", "-vf", band,
         "-f", "rawvideo", "-"],
        check=True, capture_output=True).stdout
    size = width * CELL_PX
    frames = [raw[i:i + size] for i in range(0, len(raw) - size + 1, size)]
    if len(frames) != len(times):
        sys.exit(f"ffmpeg gave {len(frames)} frames but ffprobe {len(times)} timestamps")
    return [(float(t), decode_cells(cell_levels(f, width))) for t, f in zip(times, frames) if t != "N/A"]


def report(result, stream_fps):
    """Readable summary of analyze()'s result."""
    lines = [f"video frames: {result['samples']} ({result['unreadable']} without a readable barcode)"]
    rec = result.get("recording_fps")
    if rec:
        lines.append(f"recording: {rec:.1f} fps")
        if rec < 1.9 * stream_fps:
            lines.append(f"  warning: below 2 x {stream_fps} fps, so frames the recording missed count as dropped."
                         " Read 'dropped' as an upper bound; the intervals are still right to within one recording frame.")
    if "expected" not in result:
        lines.append("not enough readable frames: is the motion test running, and is the barcode at the bottom fully in the video?")
        return "\n".join(lines)
    lines += [
        f"frames shown: {result['shown']} of {result['expected']}, dropped {result['dropped']} ({result['drop_percent']:.2f}%)",
        f"delivered: {result['delivered_fps']:.2f} fps (stream {stream_fps} fps)",
        "time between new frames (p50/p95/p99/max): "
        f"{result['p50']:.2f}/{result['p95']:.2f}/{result['p99']:.2f}/{result['max']:.2f} ms",
        f"late (>{result['late_ms']:.2f} ms): {result['late']}",
        f"freezes (>{FREEZE_MS} ms): {result['freezes']}, {result['freeze_ms']:.0f} ms in total",
    ]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("video")
    parser.add_argument("--fps", type=int, default=120, help="frame rate the stream was set to (default 120)")
    parser.add_argument("--crop", default="0:0:iw:ih",
                        help="X:Y:W:H of the streamed screen inside the video, for a camera video (default: whole video)")
    args = parser.parse_args()
    for tool in ("ffmpeg", "ffprobe"):
        if not shutil.which(tool):
            sys.exit(f"{tool} not found: brew install ffmpeg")
    print(report(analyze(read_video(args.video, args.crop), args.fps), args.fps))


if __name__ == "__main__":
    main()
