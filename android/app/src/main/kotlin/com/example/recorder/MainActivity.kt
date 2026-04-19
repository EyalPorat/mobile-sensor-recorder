package com.example.recorder

import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private val sensorManager by lazy {
        getSystemService(SENSOR_SERVICE) as SensorManager
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // ── Camera info (one-shot) ────────────────────────────────────────────
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "visnav/camera_info",
        ).setMethodCallHandler { call, result ->
            if (call.method == "getBackCameraInfo") {
                val cameraManager = getSystemService(CAMERA_SERVICE) as CameraManager
                val out = mutableListOf<Map<String, Any>>()
                for (id in cameraManager.cameraIdList) {
                    val chars  = cameraManager.getCameraCharacteristics(id)
                    val facing = chars.get(CameraCharacteristics.LENS_FACING)
                    if (facing == CameraCharacteristics.LENS_FACING_BACK) {
                        val fl     = chars.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)
                        val focal  = fl?.minOrNull()?.toDouble() ?: 0.0
                        val orient = chars.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
                        out.add(mapOf("id" to id, "focalLength" to focal,
                                      "sensorOrientation" to orient))
                    }
                }
                result.success(out)
            } else {
                result.notImplemented()
            }
        }

        // ── Compass stream (continuous) ───────────────────────────────────────
        // Emits Map { "heading_deg": Double, "accuracy": Int (0–3) } on every
        // rotation-vector update.  TYPE_ROTATION_VECTOR is a fused sensor that
        // handles tilt compensation internally; no manual pitch/roll math needed.
        // Magnetic declination for Israel (Tel Aviv ~32 °N, 35 °E) is ≈ +4.4 °.
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "visnav/compass",
        ).setStreamHandler(CompassStreamHandler(sensorManager))
    }
}

// ─────────────────────────────────────────────────────────────────────────────

private class CompassStreamHandler(
    private val sensorManager: SensorManager,
) : EventChannel.StreamHandler, SensorEventListener {

    private var sink: EventChannel.EventSink? = null

    // TYPE_ROTATION_VECTOR — device-fused orientation (accel + gyro + mag).
    // Provides tilt-compensated azimuth with no manual math required.
    private val rotVec    = sensorManager.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
    // TYPE_MAGNETIC_FIELD — used only to track calibration accuracy (0–3).
    private val magSensor = sensorManager.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD)

    private var magAccuracy = SensorManager.SENSOR_STATUS_UNRELIABLE

    // Fixed declination for the Israeli road network (true = magnetic + decl).
    private val DECLINATION_DEG = 4.4f

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
        sensorManager.registerListener(this, rotVec,    SensorManager.SENSOR_DELAY_NORMAL)
        sensorManager.registerListener(this, magSensor, SensorManager.SENSOR_DELAY_NORMAL)
    }

    override fun onCancel(arguments: Any?) {
        sensorManager.unregisterListener(this)
        sink = null
    }

    override fun onAccuracyChanged(sensor: Sensor, accuracy: Int) {
        if (sensor.type == Sensor.TYPE_MAGNETIC_FIELD) {
            magAccuracy = accuracy   // 0=UNRELIABLE … 3=HIGH
        }
    }

    override fun onSensorChanged(event: SensorEvent) {
        if (event.sensor.type != Sensor.TYPE_ROTATION_VECTOR) return

        val R = FloatArray(9)
        SensorManager.getRotationMatrixFromVector(R, event.values)

        // The back camera's optical axis is −Z in device frame: [0, 0, −1].
        // Rotate into world frame (X=East, Y=North, Z=Up) using:
        //   cam_world = R × [0, 0, −1]  =  −(third column of R)
        // R is stored row-major as a flat FloatArray:
        //   R[0] R[1] R[2]      ← row 0
        //   R[3] R[4] R[5]      ← row 1
        //   R[6] R[7] R[8]      ← row 2
        // Third column = R[2], R[5], R[8]  →  cam_world = −R[2], −R[5], −R[8]
        val camEast  = -R[2]   // East  (world X)
        val camNorth = -R[5]   // North (world Y)
        // camUp   = -R[8]   // not needed for horizontal bearing

        // Bearing from North, clockwise (atan2 convention: atan2(east, north)).
        // Works for any phone orientation: upright, landscape, flat, pitched up
        // or down.  If the camera points mostly skyward camEast/camNorth are both
        // near-zero and the bearing is noisy — but that never happens while driving.
        val bearingRad = Math.atan2(camEast.toDouble(), camNorth.toDouble())
        val headingDeg = ((Math.toDegrees(bearingRad) + DECLINATION_DEG + 360.0) % 360.0)

        sink?.success(mapOf(
            "heading_deg" to headingDeg,
            "accuracy"    to magAccuracy,
        ))
    }
}
