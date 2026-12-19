#!/usr/bin/env python3
"""Measure A/V sync in a spike-soak recording.

spike-soak puts one tick of full-white video and a 2 kHz beep on the program
from the same tick every 10 s. This finds both and prints the offset of each
beep from its flash (positive = audio late).

    python3 Spikes/check-sync.py recording.mp4
"""
import struct, subprocess, sys

path = sys.argv[1]

# Video: mean luma per frame, with timestamps.
out = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-vf",
                      "signalstats,metadata=mode=print:key=lavfi.signalstats.YAVG:file=-",
                      "-an", "-f", "null", "-"], capture_output=True, text=True).stdout
flashes, t = [], None
for line in out.splitlines():
    if "pts_time:" in line:
        t = float(line.split("pts_time:")[1].split()[0])
    elif "YAVG=" in line and t is not None:
        if float(line.split("YAVG=")[1]) > 220 and (not flashes or t - flashes[-1] > 1):
            flashes.append(t)

# Audio: 2 kHz beep onsets (loud samples; the background tone is quiet).
raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-vn", "-ac", "1", "-ar", "48000", "-f", "s16le", "-"],
                     capture_output=True).stdout
samples = struct.unpack(f"<{len(raw)//2}h", raw)
beeps, last = [], -10.0
for i, s in enumerate(samples):
    if abs(s) > 16000:
        ts = i / 48000
        if ts - last > 1:
            beeps.append(ts)
        last = ts

print(f"flashes: {len(flashes)}  beeps: {len(beeps)}")
offsets = []
for f in flashes:
    near = [b for b in beeps if abs(b - f) < 1]
    if near:
        offsets.append((near[0] - f) * 1000)
        print(f"  flash {f:8.3f}s  beep {near[0]:8.3f}s  offset {offsets[-1]:+7.1f} ms")
if offsets:
    print(f"mean offset {sum(offsets)/len(offsets):+.1f} ms, spread {max(offsets)-min(offsets):.1f} ms")
