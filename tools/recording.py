"""Recorder ZIP loader — shared by replay.py and vpr_benchmark.py.

Parses a ZIP exported from the Android recorder app into per-frame tick dicts.
One tick per JPEG frame; each tick carries the most recent sensor readings at
or before the frame timestamp.

Tick dict keys
--------------
t           float   unix seconds
accel       [x,y,z] m/s²
gyro        [x,y,z] rad/s
image_path  str     absolute path inside the extracted temp dir
mag         [x,y,z] optional
heading_deg float   optional — camera-bearing degrees true north, accuracy ≥ 2
gps         dict    optional — {lat, lon, accuracy_m, speed_mps}
gt_lat      float   optional — GPS latitude (same as gps.lat; used as ground truth)
gt_lon      float   optional — GPS longitude
"""
from __future__ import annotations

import bisect
import json
import tempfile
import zipfile
from pathlib import Path


_GPS_STALE_MS = 2_000   # ignore GPS older than 2 s relative to the frame


def load_zip(path: Path) -> tuple[list[dict], tempfile.TemporaryDirectory]:
    """Extract a recorder ZIP and return (entries, tmp_dir).

    *tmp_dir* must remain alive for as long as callers use entries, because
    the ``image_path`` values inside entries point into it.  Call
    ``tmp_dir.cleanup()`` when done (or use a try/finally).
    """
    tmp = tempfile.TemporaryDirectory()
    with zipfile.ZipFile(path) as zf:
        zf.extractall(tmp.name)

    tmp_dir = Path(tmp.name)
    sensor_file = tmp_dir / "sensors.jsonl"
    if not sensor_file.exists():
        tmp.cleanup()
        raise FileNotFoundError(f"sensors.jsonl not found inside {path}")

    gps_t:     list[int]   = []
    gps_v:     list[dict]  = []
    accel_t:   list[int]   = []
    accel_v:   list[list]  = []
    gyro_t:    list[int]   = []
    gyro_v:    list[list]  = []
    mag_t:     list[int]   = []
    mag_v:     list[list]  = []
    heading_t: list[int]   = []
    heading_v: list[float] = []

    with open(sensor_file) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            obj   = json.loads(line)
            t_ms  = int(obj["t"])
            typ   = obj["type"]
            if typ == "gps":
                gps_t.append(t_ms)
                gps_v.append({
                    "lat":        obj["lat"],
                    "lon":        obj["lon"],
                    "accuracy_m": obj["accuracy_m"],
                    "speed_mps":  obj.get("speed_mps", 0.0),
                })
            elif typ == "accel":
                accel_t.append(t_ms)
                accel_v.append([obj["x"], obj["y"], obj["z"]])
            elif typ == "gyro":
                gyro_t.append(t_ms)
                gyro_v.append([obj["x"], obj["y"], obj["z"]])
            elif typ == "mag":
                mag_t.append(t_ms)
                mag_v.append([obj["x"], obj["y"], obj["z"]])
            elif typ == "heading":
                # Only accept medium/high-accuracy readings (accuracy >= 2).
                if obj.get("accuracy", 0) >= 2:
                    heading_t.append(t_ms)
                    heading_v.append(float(obj["deg"]))

    def _last_before(ts: list[int], vs: list, t_ms: int):
        idx = bisect.bisect_right(ts, t_ms) - 1
        return vs[idx] if idx >= 0 else None

    frames = sorted(tmp_dir.glob("*.jpg"), key=lambda p: int(p.stem))
    if not frames:
        tmp.cleanup()
        raise FileNotFoundError(f"No .jpg frames found inside {path}")

    entries: list[dict] = []
    for frame_path in frames:
        t_ms = int(frame_path.stem)

        accel   = _last_before(accel_t,   accel_v,   t_ms) or [0.0, 0.0, 0.0]
        gyro    = _last_before(gyro_t,    gyro_v,    t_ms) or [0.0, 0.0, 0.0]
        mag     = _last_before(mag_t,     mag_v,     t_ms)
        heading = _last_before(heading_t, heading_v, t_ms)

        entry: dict = {
            "t":          t_ms / 1000.0,
            "accel":      accel,
            "gyro":       gyro,
            "image_path": str(frame_path),
        }
        if mag is not None:
            entry["mag"] = mag
        if heading is not None:
            entry["heading_deg"] = heading

        gps_idx = bisect.bisect_right(gps_t, t_ms) - 1
        if gps_idx >= 0 and (t_ms - gps_t[gps_idx]) <= _GPS_STALE_MS:
            entry["gps"]    = gps_v[gps_idx]
            entry["gt_lat"] = gps_v[gps_idx]["lat"]
            entry["gt_lon"] = gps_v[gps_idx]["lon"]

        entries.append(entry)

    return entries, tmp
