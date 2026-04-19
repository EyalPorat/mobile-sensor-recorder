import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:geolocator/geolocator.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'calibration_screen.dart';
import 'compass_service.dart';
import 'logs_screen.dart';

// Pairs a camera description with a label and an optional fixed zoom level.
// zoomLevel != null → call setZoomLevel after init (used for synthetic
// telephoto when the physical lens lives behind Camera 0's logical camera).
class _CameraOption {
  final CameraDescription description;
  final String label;          // e.g. "0.6×", "1×", "3×"
  final double maxZoom;
  final double? zoomLevel;     // null = native FOV

  const _CameraOption({
    required this.description,
    required this.label,
    required this.maxZoom,
    this.zoomLevel,
  });
}

class RecorderScreen extends StatefulWidget {
  const RecorderScreen({super.key});

  @override
  State<RecorderScreen> createState() => _RecorderScreenState();
}

enum _AppState { initialising, permissionDenied, ready, recording, stopped }

class _RecorderScreenState extends State<RecorderScreen> {
  static const _channel = MethodChannel('visnav/camera_info');

  _AppState _state = _AppState.initialising;

  List<_CameraOption> _options = [];
  int _activeIndex = 0;
  CameraController? _camera;

  Directory? _sessionDir;
  IOSink? _sink;
  bool _looping = false;

  int _frameCount = 0;
  String? _savedPath;

  final List<StreamSubscription<dynamic>> _subs = [];

  // Compass — live accuracy badge + heading logging during recording.
  StreamSubscription<CompassReading>? _compassSub;
  int _compassAccuracy = 0; // 0=unreliable … 3=high

  // -------------------------------------------------------------------------
  // Lifecycle
  // -------------------------------------------------------------------------

  @override
  void initState() {
    super.initState();
    // Start compass service once; both this screen and CalibrationScreen share it.
    CompassService.instance.start();
    _compassSub = CompassService.instance.stream.listen((r) {
      if (mounted) setState(() => _compassAccuracy = r.accuracy);
      // Log heading event whenever recording.
      if (_sink != null) {
        _writeLine({
          't':        DateTime.now().millisecondsSinceEpoch,
          'type':     'heading',
          'deg':      r.headingDeg,
          'accuracy': r.accuracy,
        });
      }
    });
    _init();
  }

  @override
  void dispose() {
    _looping = false;
    WakelockPlus.disable();
    _compassSub?.cancel();
    CompassService.instance.stop();
    for (final s in _subs) { s.cancel(); }
    _sink?.close();
    _camera?.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // Initialisation
  // -------------------------------------------------------------------------

  Future<void> _init() async {
    final cameraStatus = await Permission.camera.request();
    await Permission.locationWhenInUse.request();

    if (!cameraStatus.isGranted) {
      if (mounted) setState(() => _state = _AppState.permissionDenied);
      return;
    }

    final all = await availableCameras();
    if (all.isEmpty) {
      if (mounted) setState(() => _state = _AppState.permissionDenied);
      return;
    }

    final back = all
        .where((c) => c.lensDirection == CameraLensDirection.back)
        .toList();
    if (back.isEmpty) back.add(all.first);

    _options = await _buildOptions(back);
    await _activateCamera(0);
  }

  // -------------------------------------------------------------------------
  // Query focal lengths + any extra cameras from Android's Camera2 HAL.
  // Returns a list of {id, focalLength, sensorOrientation}.
  // -------------------------------------------------------------------------

  Future<List<Map<String, dynamic>>> _getNativeCameraInfo() async {
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('getBackCameraInfo');
      if (raw == null) return [];
      return raw
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
    } catch (_) {
      return [];
    }
  }

  // -------------------------------------------------------------------------
  // Build _CameraOption list with accurate labels from focal lengths.
  // -------------------------------------------------------------------------

  Future<List<_CameraOption>> _buildOptions(
    List<CameraDescription> flutterCameras,
  ) async {
    // Query Android for focal lengths — may also expose cameras not in
    // Flutter's list (e.g. telephoto physical camera on some devices).
    final nativeInfos = await _getNativeCameraInfo();
    final flutterById = {for (final c in flutterCameras) c.name: c};
    final focalById = <String, double>{};
    final extraDescs = <CameraDescription>[];   // cameras only in native list

    for (final info in nativeInfos) {
      final id     = info['id'] as String;
      final focal  = (info['focalLength'] as num).toDouble();
      final orient = (info['sensorOrientation'] as num).toInt();
      focalById[id] = focal;
      if (!flutterById.containsKey(id)) {
        // Camera2 knows about this camera but Flutter doesn't — try it anyway.
        extraDescs.add(CameraDescription(
          name: id,
          lensDirection: CameraLensDirection.back,
          sensorOrientation: orient,
        ));
      }
    }

    // Probe all cameras: Flutter-enumerated first, then extras.
    final toProbe = [...flutterCameras, ...extraDescs];

    // Entries: (CameraDescription, maxZoom, wasExtra)
    final entries = <(CameraDescription, double, bool)>[];
    for (final cam in toProbe) {
      final isExtra = !flutterById.containsKey(cam.name);
      final ctrl = CameraController(
        cam,
        ResolutionPreset.low,
        enableAudio: false,
      );
      double maxZoom = 1.0;
      bool ok = false;
      try {
        await ctrl.initialize();
        maxZoom = await ctrl.getMaxZoomLevel();
        ok = true;
      } catch (_) {
        // Extra cameras that fail to init are dropped below.
        ok = !isExtra;
      } finally {
        await ctrl.dispose();
      }
      if (ok) entries.add((cam, maxZoom, isExtra));
    }

    // Sort ascending by max zoom: widest FOV first (ultrawide → main → tele).
    entries.sort((a, b) => a.$2.compareTo(b.$2));

    // Compute labels.  Prefer focal lengths (accurate); fall back to maxZoom.
    final hasFocals = focalById.values.any((f) => f > 0);

    List<_CameraOption> options;

    if (hasFocals) {
      // Find the "main" camera = the one with the median focal length.
      final sorted = [...entries]
        ..sort((a, b) =>
            (focalById[a.$1.name] ?? 0).compareTo(focalById[b.$1.name] ?? 0));
      final refFocal = (focalById[sorted[sorted.length ~/ 2].$1.name] ?? 1.0)
          .clamp(1.0, double.infinity);

      options = entries.map((e) {
        final (cam, zoom, _) = e;
        final focal = focalById[cam.name] ?? 0.0;
        final relative = focal > 0 ? focal / refFocal : zoom / (entries[entries.length ~/ 2].$2);
        return _CameraOption(
          description: cam,
          label: _formatZoom(relative),
          maxZoom: zoom,
        );
      }).toList();
    } else {
      // No focal data — use maxZoom ratios (imprecise but better than nothing).
      final refZoom = entries[entries.length ~/ 2].$2;
      options = entries.map((e) {
        final (cam, zoom, _) = e;
        return _CameraOption(
          description: cam,
          label: _formatZoom(zoom / refZoom),
          maxZoom: zoom,
        );
      }).toList();
    }

    // If no physical telephoto was found in the list, synthesize one using the
    // main camera at 3× zoom.  Android's logical camera HAL hardware-switches
    // to the telephoto sensor at that level on multi-lens phones.
    final hasHighTele = options.any((o) {
      final focal = focalById[o.description.name] ?? 0.0;
      final refFocal = hasFocals
          ? (focalById[options[options.length ~/ 2].description.name] ?? 1.0)
          : 1.0;
      return focal > 0 && focal / refFocal >= 2.5;
    });

    if (!hasHighTele) {
      // Find the highest-maxZoom camera — that is the logical main/tele camera.
      final mainOpt = options.reduce((a, b) => a.maxZoom >= b.maxZoom ? a : b);
      if (mainOpt.maxZoom >= 3.0) {
        options = [
          ...options,
          _CameraOption(
            description: mainOpt.description,
            label: '3×',
            maxZoom: mainOpt.maxZoom,
            zoomLevel: 3.0,
          ),
        ];
      }
    }

    return options;
  }

  static String _formatZoom(double relative) {
    final rounded = (relative * 10).round() / 10;
    return rounded == rounded.truncateToDouble()
        ? '${rounded.toInt()}×'
        : '$rounded×';
  }

  // -------------------------------------------------------------------------
  // Camera switching
  // -------------------------------------------------------------------------

  Future<void> _activateCamera(int index) async {
    final previous = _camera;
    _camera = null;
    await previous?.dispose();

    final opt  = _options[index];
    final ctrl = CameraController(
      opt.description,
      ResolutionPreset.medium,
      enableAudio: false,
    );
    await ctrl.initialize();
    await ctrl.setFlashMode(FlashMode.off);
    if (opt.zoomLevel != null) {
      await ctrl.setZoomLevel(opt.zoomLevel!);
    }

    if (!mounted) {
      await ctrl.dispose();
      return;
    }

    setState(() {
      _camera      = ctrl;
      _activeIndex = index;
      if (_state == _AppState.initialising) _state = _AppState.ready;
    });
  }

  // -------------------------------------------------------------------------
  // Recording control
  // -------------------------------------------------------------------------

  Future<void> _startRecording() async {
    final docs      = await getApplicationDocumentsDirectory();
    final sessionMs = DateTime.now().millisecondsSinceEpoch;
    _sessionDir = Directory('${docs.path}/recordings/$sessionMs')
      ..createSync(recursive: true);

    _sink = File('${_sessionDir!.path}/sensors.jsonl')
        .openWrite(mode: FileMode.writeOnly);

    _startSensors();

    _frameCount = 0;
    _looping    = true;
    WakelockPlus.enable();
    setState(() => _state = _AppState.recording);
    _captureLoop();
  }

  Future<void> _stopRecording() async {
    _looping = false;
    WakelockPlus.disable();
    setState(() => _state = _AppState.stopped);

    for (final s in _subs) { s.cancel(); }
    _subs.clear();

    await _sink?.flush();
    await _sink?.close();
    _sink = null;

    if (mounted) setState(() => _savedPath = _sessionDir?.path);
  }

  // -------------------------------------------------------------------------
  // Frame capture
  // -------------------------------------------------------------------------

  Future<void> _captureLoop() async {
    while (_looping) {
      final t0      = DateTime.now().millisecondsSinceEpoch;
      await _captureFrame();
      final elapsed = DateTime.now().millisecondsSinceEpoch - t0;
      final wait    = (500 - elapsed).clamp(0, 500);
      if (wait > 0) await Future.delayed(Duration(milliseconds: wait));
    }
  }

  Future<void> _captureFrame() async {
    if (_camera == null) return;
    try {
      final XFile xfile = await _camera!.takePicture();
      final int ts      = DateTime.now().millisecondsSinceEpoch;
      final String dest = '${_sessionDir!.path}/$ts.jpg';
      // Compress to ~60% JPEG quality in the background (fire-and-forget).
      // Reduces file size ~4× vs. camera default with negligible visual loss
      // for navigation purposes.
      xfile.readAsBytes().then((bytes) async {
        final compressed = await FlutterImageCompress.compressWithList(
          bytes,
          quality: 60,
          format: CompressFormat.jpeg,
        );
        await File(dest).writeAsBytes(compressed);
      });
      if (mounted) setState(() => _frameCount++);
    } catch (_) {}
  }

  // -------------------------------------------------------------------------
  // Sensor streams
  // -------------------------------------------------------------------------

  void _startSensors() {
    Geolocator.checkPermission().then((perm) {
      if (perm == LocationPermission.always ||
          perm == LocationPermission.whileInUse) {
        _subs.add(
          Geolocator.getPositionStream(
            locationSettings:
                const LocationSettings(accuracy: LocationAccuracy.best),
          ).listen(_onGps, onError: (_) {}),
        );
      }
    });

    _subs.add(userAccelerometerEventStream().listen(_onAccel));
    _subs.add(gyroscopeEventStream().listen(_onGyro));
    _subs.add(magnetometerEventStream().listen(_onMag));
  }

  void _writeLine(Map<String, dynamic> data) =>
      _sink?.writeln(jsonEncode(data));

  void _onGps(Position p) => _writeLine({
        't':          DateTime.now().millisecondsSinceEpoch,
        'type':       'gps',
        'lat':        p.latitude,
        'lon':        p.longitude,
        'accuracy_m': p.accuracy,
        'speed_mps':  p.speed,
        'altitude_m': p.altitude,
      });

  void _onAccel(UserAccelerometerEvent e) => _writeLine({
        't':    DateTime.now().millisecondsSinceEpoch,
        'type': 'accel',
        'x':    e.x, 'y': e.y, 'z': e.z,
      });

  void _onGyro(GyroscopeEvent e) => _writeLine({
        't':    DateTime.now().millisecondsSinceEpoch,
        'type': 'gyro',
        'x':    e.x, 'y': e.y, 'z': e.z,
      });

  void _onMag(MagnetometerEvent e) => _writeLine({
        't':    DateTime.now().millisecondsSinceEpoch,
        'type': 'mag',
        'x':    e.x, 'y': e.y, 'z': e.z,
      });

  // -------------------------------------------------------------------------
  // UI
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(child: _buildBody()),
    );
  }

  Widget _buildBody() {
    switch (_state) {
      case _AppState.initialising:
        return const Center(
          child: CircularProgressIndicator(color: Colors.white),
        );

      case _AppState.permissionDenied:
        return const Center(
          child: Text(
            'Camera permission is required.',
            style: TextStyle(color: Colors.white),
          ),
        );

      case _AppState.ready:
      case _AppState.recording:
      case _AppState.stopped:
        return Column(
          children: [
            Expanded(child: CameraPreview(_camera!)),
            _buildControls(),
          ],
        );
    }
  }

  Widget _buildCameraSelector() {
    final isRecording = _state == _AppState.recording;

    return Center(
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white10,
          borderRadius: BorderRadius.circular(24),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(_options.length, (i) {
            final selected = i == _activeIndex;
            return GestureDetector(
              onTap: isRecording ? null : () => _activateCamera(i),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                padding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 7),
                decoration: BoxDecoration(
                  color: selected ? Colors.white : Colors.transparent,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  _options[i].label,
                  style: TextStyle(
                    color: isRecording
                        ? (selected ? Colors.black38 : Colors.white30)
                        : (selected ? Colors.black : Colors.white),
                    fontWeight:
                        selected ? FontWeight.bold : FontWeight.normal,
                    fontSize: 14,
                  ),
                ),
              ),
            );
          }),
        ),
      ),
    );
  }

  Widget _buildControls() {
    return Container(
      color: Colors.black,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_options.length > 1)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _buildCameraSelector(),
            ),
          if (_state == _AppState.recording)
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Text(
                'Frames: $_frameCount',
                style:
                    const TextStyle(color: Colors.white, fontSize: 20),
              ),
            ),
          if (_state == _AppState.stopped && _savedPath != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Text(
                'Saved to:\n$_savedPath',
                textAlign: TextAlign.center,
                style: const TextStyle(
                    color: Colors.greenAccent, fontSize: 13),
              ),
            ),
          _buildButton(),
          if (_state != _AppState.recording) ...[
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _buildCompassBadge(),
                const SizedBox(width: 12),
                TextButton.icon(
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const CalibrationScreen()),
                  ),
                  icon: const Icon(Icons.compass_calibration,
                      color: Colors.white54, size: 18),
                  label: const Text('Calibrate',
                      style: TextStyle(color: Colors.white54)),
                ),
              ],
            ),
            TextButton.icon(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const LogsScreen()),
              ),
              icon: const Icon(Icons.list, color: Colors.white54),
              label: const Text(
                'View Logs',
                style: TextStyle(color: Colors.white54),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCompassBadge() {
    const colors = [Colors.red, Colors.orange, Colors.yellow, Colors.green];
    const labels = ['!', '↓', '~', '✓'];
    final color = colors[_compassAccuracy];
    const labels2 = ['Unreliable', 'Low', 'Medium', 'High'];
    return Tooltip(
      message: 'Compass: ${labels2[_compassAccuracy]}',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: color.withAlpha(30),
          border: Border.all(color: color),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.explore, color: color, size: 14),
            const SizedBox(width: 4),
            Text(labels[_compassAccuracy],
                style: TextStyle(color: color, fontSize: 12,
                    fontWeight: FontWeight.bold)),
          ],
        ),
      ),
    );
  }

  Widget _buildButton() {
    final bool isRecording = _state == _AppState.recording;
    return FilledButton.icon(
      onPressed: switch (_state) {
        _AppState.ready     => _startRecording,
        _AppState.stopped   => _startRecording,
        _AppState.recording => _stopRecording,
        _ => null,
      },
      icon: Icon(isRecording ? Icons.stop : Icons.fiber_manual_record),
      label: Text(isRecording ? 'Stop' : 'Record'),
      style: FilledButton.styleFrom(
        backgroundColor: isRecording ? Colors.red : Colors.white,
        foregroundColor: isRecording ? Colors.white : Colors.black,
        minimumSize: const Size(160, 52),
      ),
    );
  }
}
