import 'dart:async';

import 'package:flutter/services.dart';

/// Geographic heading + magnetometer calibration accuracy from Android's fused
/// rotation-vector sensor (TYPE_ROTATION_VECTOR + TYPE_MAGNETIC_FIELD).
class CompassReading {
  final double headingDeg; // 0 = North, 90 = East, clockwise
  final int accuracy;      // 0 = unreliable, 1 = low, 2 = medium, 3 = high

  const CompassReading({required this.headingDeg, required this.accuracy});

  String get accuracyLabel => const ['Unreliable', 'Low', 'Medium', 'High'][accuracy];
  bool get isCalibrated    => accuracy >= 3;
}

/// Singleton that owns the single Android EventChannel subscription and
/// fan-outs to any number of Dart listeners via a broadcast StreamController.
///
/// Call [start] once (e.g. from RecorderScreen.initState) and [stop] from
/// dispose.  CalibrationScreen and RecorderScreen both subscribe to [stream]
/// without needing their own channel subscriptions.
class CompassService {
  CompassService._();
  static final CompassService instance = CompassService._();

  static const _channel = EventChannel('visnav/compass');

  final _controller = StreamController<CompassReading>.broadcast();
  StreamSubscription<dynamic>? _sub;
  CompassReading? _last;

  Stream<CompassReading> get stream => _controller.stream;

  /// Most-recently received reading, or null before first event.
  CompassReading? get last => _last;

  void start() {
    _sub ??= _channel.receiveBroadcastStream().listen(
      (dynamic data) {
        final map     = Map<String, dynamic>.from(data as Map);
        final reading = CompassReading(
          headingDeg: (map['heading_deg'] as num).toDouble(),
          accuracy:   (map['accuracy']   as num).toInt(),
        );
        _last = reading;
        _controller.add(reading);
      },
      onError: (_) {},
    );
  }

  void stop() {
    _sub?.cancel();
    _sub = null;
  }
}
