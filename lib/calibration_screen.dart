import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'compass_service.dart';

class CalibrationScreen extends StatefulWidget {
  const CalibrationScreen({super.key});

  @override
  State<CalibrationScreen> createState() => _CalibrationScreenState();
}

class _CalibrationScreenState extends State<CalibrationScreen> {
  StreamSubscription<CompassReading>? _sub;
  CompassReading _reading = const CompassReading(headingDeg: 0, accuracy: 0);

  @override
  void initState() {
    super.initState();
    // Seed from last known reading so needle doesn't start at 0.
    if (CompassService.instance.last != null) {
      _reading = CompassService.instance.last!;
    }
    _sub = CompassService.instance.stream.listen((r) {
      if (mounted) setState(() => _reading = r);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  // ── colour scheme keyed by accuracy 0–3 ──────────────────────────────────

  static const _colors = [Colors.red, Colors.orange, Colors.yellow, Colors.green];

  @override
  Widget build(BuildContext context) {
    final color      = _colors[_reading.accuracy];
    final calibrated = _reading.isCalibrated;

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Compass Calibration'),
      ),
      body: Padding(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
        child: Column(
          children: [
            // ── Accuracy badge ──────────────────────────────────────────────
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
              decoration: BoxDecoration(
                color: color.withAlpha(40),
                border: Border.all(color: color, width: 1.5),
                borderRadius: BorderRadius.circular(24),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.compass_calibration, color: color, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    'Accuracy: ${_reading.accuracyLabel}',
                    style: TextStyle(
                      color: color,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 36),

            // ── Compass dial ────────────────────────────────────────────────
            SizedBox(
              width: 200,
              height: 200,
              child: CustomPaint(
                painter: _CompassPainter(
                  headingDeg: _reading.headingDeg,
                  ringColor: color,
                ),
              ),
            ),

            const SizedBox(height: 16),
            Text(
              '${_reading.headingDeg.round()}°  •  ${_reading.accuracyLabel}',
              style: const TextStyle(color: Colors.white54, fontSize: 14),
            ),

            const SizedBox(height: 32),

            // ── Instructions ────────────────────────────────────────────────
            if (!calibrated) ...[
              const Text(
                'Move your phone in a figure-8 pattern\n'
                'until accuracy reaches High.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white70, fontSize: 15, height: 1.5),
              ),
              const SizedBox(height: 24),
              const _FigureEightDiagram(),
            ] else ...[
              const Icon(Icons.check_circle_outline, color: Colors.green, size: 52),
              const SizedBox(height: 12),
              const Text(
                'Compass calibrated — ready to record.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.greenAccent, fontSize: 15),
              ),
            ],

            const Spacer(),

            // ── Done button ─────────────────────────────────────────────────
            SizedBox(
              width: double.infinity,
              height: 52,
              child: FilledButton(
                onPressed: () => Navigator.pop(context),
                style: FilledButton.styleFrom(
                  backgroundColor:
                      calibrated ? Colors.green : Colors.white24,
                ),
                child: Text(
                  calibrated ? 'Done' : 'Close',
                  style: const TextStyle(fontSize: 16),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Compass painter ──────────────────────────────────────────────────────────

class _CompassPainter extends CustomPainter {
  final double headingDeg;
  final Color ringColor;

  const _CompassPainter({required this.headingDeg, required this.ringColor});

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    final r  = cx - 4;

    // Outer ring
    canvas.drawCircle(
      Offset(cx, cy),
      r,
      Paint()
        ..color = ringColor.withAlpha(80)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );

    // Cardinal tick marks + labels
    const cardinals = ['N', 'E', 'S', 'W'];
    final labelPaint = TextPainter(textDirection: TextDirection.ltr);
    for (int i = 0; i < 4; i++) {
      final angle = i * math.pi / 2 - math.pi / 2; // 0=up = North
      final tickOuter = Offset(cx + (r - 2) * math.cos(angle),
                               cy + (r - 2) * math.sin(angle));
      final tickInner = Offset(cx + (r - 12) * math.cos(angle),
                               cy + (r - 12) * math.sin(angle));
      canvas.drawLine(tickOuter, tickInner,
          Paint()..color = Colors.white54..strokeWidth = 2);

      labelPaint
        ..text = TextSpan(
            text: cardinals[i],
            style: TextStyle(
              color: i == 0 ? Colors.red : Colors.white54,
              fontSize: 13,
              fontWeight: FontWeight.bold,
            ))
        ..layout();
      final lx = cx + (r - 26) * math.cos(angle) - labelPaint.width  / 2;
      final ly = cy + (r - 26) * math.sin(angle) - labelPaint.height / 2;
      labelPaint.paint(canvas, Offset(lx, ly));
    }

    // Needle — red half points North (heading direction)
    final angleRad = (headingDeg - 90) * math.pi / 180; // CSS-style → math angle
    final needleLen = r - 28.0;

    // Red (north-pointing) half
    canvas.drawLine(
      Offset(cx, cy),
      Offset(cx + needleLen * math.cos(angleRad),
             cy + needleLen * math.sin(angleRad)),
      Paint()
        ..color = Colors.red
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round,
    );
    // White (south-pointing) half
    canvas.drawLine(
      Offset(cx, cy),
      Offset(cx - (needleLen * 0.6) * math.cos(angleRad),
             cy - (needleLen * 0.6) * math.sin(angleRad)),
      Paint()
        ..color = Colors.white70
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round,
    );

    // Centre dot
    canvas.drawCircle(Offset(cx, cy), 4, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(_CompassPainter old) => old.headingDeg != headingDeg
      || old.ringColor != ringColor;
}

// ── Figure-8 diagram (static SVG-style path via CustomPaint) ─────────────────

class _FigureEightDiagram extends StatelessWidget {
  const _FigureEightDiagram();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 120,
      height: 80,
      child: CustomPaint(painter: _FigureEightPainter()),
    );
  }
}

class _FigureEightPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white38
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;

    final w = size.width;
    final h = size.height;
    final rx = w * 0.22;
    final ry = h * 0.35;
    final cx1 = w * 0.28;
    final cx2 = w * 0.72;
    final cy  = h / 2;

    final path = Path()
      ..addOval(Rect.fromCenter(center: Offset(cx1, cy), width: rx * 2, height: ry * 2))
      ..addOval(Rect.fromCenter(center: Offset(cx2, cy), width: rx * 2, height: ry * 2));

    canvas.drawPath(path, paint);

    // Arrow hint at top of right lobe
    final arrowX = cx2;
    final arrowY = cy - ry;
    canvas.drawLine(
      Offset(arrowX - 6, arrowY + 6),
      Offset(arrowX,     arrowY),
      paint..color = Colors.white60,
    );
    canvas.drawLine(
      Offset(arrowX + 6, arrowY + 6),
      Offset(arrowX,     arrowY),
      paint,
    );
  }

  @override
  bool shouldRepaint(_FigureEightPainter _) => false;
}
