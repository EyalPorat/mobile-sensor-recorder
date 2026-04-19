# VisNav Recorder

Android app that captures synchronized camera frames and sensor data for the
[VisNav](https://github.com/eyalp/visnav) GPS-free visual navigation system.
Records drives that can be replayed offline against a pre-built Street View
reference database.

This directory is a standalone Flutter project and can be used as a git
submodule inside the parent VisNav repo.

---

## What it records

Each recording session produces a directory containing:

| File | Contents |
|---|---|
| `sensors.jsonl` | One JSON object per line: GPS, accelerometer, gyroscope, magnetometer, compass heading |
| `<unix_ms>.jpg` | Camera frame at the moment of capture (JPEG quality 60, ~2 Hz) |

Sessions are exported as a ZIP and consumed by `tools/replay.py --zip` in the
parent repo for offline replay and analysis.

---

## Sensor log format (`sensors.jsonl`)

Every line is a JSON object with a `type` field and a Unix-millisecond
timestamp `t`.

```jsonl
{"t":1713000000000,"type":"gps","lat":32.07,"lon":34.78,"accuracy_m":4.2,"speed_mps":8.3,"altitude_m":45.1}
{"t":1713000000010,"type":"accel","x":-0.12,"y":0.03,"z":9.81}
{"t":1713000000010,"type":"gyro","x":0.001,"y":-0.003,"z":0.002}
{"t":1713000000010,"type":"mag","x":18.4,"y":-12.1,"z":43.7}
{"t":1713000000050,"type":"heading","deg":47.2,"accuracy":3}
```

**Heading** (`type: "heading"`) is the camera's optical-axis bearing in degrees
true north (0 = North, 90 = East, clockwise). It is derived from Android's
`TYPE_ROTATION_VECTOR` fused sensor — tilt-compensated, works at any phone
mount angle — with a fixed +4.4° magnetic declination for Israel. Only readings
with `accuracy >= 2` (medium or high) are stored or used.

---

## Screens

### Recorder screen
- Live camera preview with camera-selector pill (tap to switch between
  ultrawide / main / telephoto lenses before recording)
- **Record / Stop** button
- Compass accuracy badge (red = unreliable → green = high) with tooltip
- Links to Calibration and Logs screens

### Calibration screen
- Live compass needle and accuracy badge
- Figure-8 motion instructions to remove hard/soft iron distortion
- Returns to recorder when accuracy reaches High

### Logs screen
- Lists all saved recording sessions with date, frame count, duration, and size
- **Share** button: zips the session on a background isolate and opens the
  Android share sheet; any failure (e.g. file too large for the target app)
  is shown as a red error banner
- **Delete** button with confirmation dialog
- Search bar to filter sessions by date

---

## Build & run

### Prerequisites
- Flutter SDK >= 3.3 (tested on 3.x stable)
- Android SDK with API level 21+ device or emulator

### Steps

```bash
cd recorder
flutter pub get
flutter run            # debug build on connected device
flutter build apk      # release APK
```

No native setup beyond standard Flutter Android is required.

### Environment
No API keys needed — all sensors are on-device.

---

## Permissions

| Permission | Why |
|---|---|
| `CAMERA` | Frame capture |
| `ACCESS_FINE_LOCATION` | GPS logging |
| `WRITE_EXTERNAL_STORAGE` | Session storage (Android < 10) |
| `WAKE_LOCK` | Keeps screen on during recording |

---

## Dependencies

| Package | Purpose |
|---|---|
| `camera` | Camera preview and frame capture |
| `geolocator` | GPS stream |
| `sensors_plus` | Accelerometer, gyroscope, magnetometer |
| `flutter_image_compress` | JPEG re-encoding at quality 60 to save space |
| `path_provider` | Session directory inside app documents |
| `permission_handler` | Runtime permission requests |
| `share_plus` | ZIP export via Android share sheet |
| `archive` | ZIP creation on background isolate |
| `wakelock_plus` | Prevent screen sleep during recording |

---

## Python integration (`tools/`)

`recorder/tools/recording.py` is a pure-Python ZIP parser used by the parent
repo's analysis scripts. Import it from the project root:

```python
from recorder.tools.recording import load_zip

entries, tmp = load_zip(Path("session.zip"))
for entry in entries:
    print(entry["t"], entry.get("heading_deg"), entry["image_path"])
tmp.cleanup()
```

Each entry is a dict with keys: `t` (unix seconds), `accel`, `gyro`,
`image_path`, and optionally `mag`, `heading_deg`, `gps`, `gt_lat`, `gt_lon`.

---

## Compass implementation

The bearing is computed from the back camera's optical axis (`[0, 0, −1]` in
device frame) rotated into world frame via the 3×3 rotation matrix from
`SensorManager.getRotationMatrixFromVector`. This gives the correct
camera-direction bearing at any phone orientation — upright, landscape, or
pitched — without the 90° flip that `getOrientation()` produces.

See `android/app/src/main/kotlin/com/example/recorder/MainActivity.kt`,
`CompassStreamHandler.onSensorChanged`.
