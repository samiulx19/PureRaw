package org.pureraw.camera

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.view.Surface
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.hypot
import kotlin.math.round

internal data class LevelReading(
    val rollDegrees: Float,
    val isLevel: Boolean
)

/**
 * Gravity-based electronic horizon level with display-rotation remapping, smooth filtering,
 * and ±1.2° level snap with 3.5° hysteresis haptic trigger (matching iOS LevelMonitor).
 */
internal class LevelMonitor(
    context: Context,
    private val displayRotationProvider: () -> Int,
    private val onUpdate: (LevelReading?) -> Unit,
    private val onSnapHaptic: () -> Unit
) : SensorEventListener {
    private val sensors = context.getSystemService(SensorManager::class.java)
    private val sensor: Sensor? =
        sensors.getDefaultSensor(Sensor.TYPE_GRAVITY) ?: sensors.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)

    val isAvailable: Boolean get() = sensor != null
    var hapticsEnabled: Boolean = true
    private var active = false
    private var smoothedDeg: Float? = null
    private var armedForHaptic = true

    fun setActive(enabled: Boolean) {
        if (enabled == active) return
        active = enabled
        if (enabled && sensor != null) {
            smoothedDeg = null
            armedForHaptic = true
            sensors.registerListener(this, sensor, SensorManager.SENSOR_DELAY_UI)
        } else {
            sensors.unregisterListener(this)
            smoothedDeg = null
            onUpdate(null)
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}

    override fun onSensorChanged(event: SensorEvent) {
        if (!active) return
        val rawX = event.values[0]
        val rawY = event.values[1]
        // Remap device coordinates into current display-oriented coordinates so portrait & landscape both work cleanly.
        val (dx, dy) = when (displayRotationProvider()) {
            Surface.ROTATION_90 -> -rawY to rawX
            Surface.ROTATION_180 -> -rawX to -rawY
            Surface.ROTATION_270 -> rawY to -rawX
            else -> rawX to rawY
        }
        // Hide level when phone is held nearly flat facing straight up/down.
        if (hypot(dx.toDouble(), dy.toDouble()) < 2.2) {
            smoothedDeg = null
            onUpdate(null)
            return
        }
        val angle = Math.toDegrees(atan2(dx.toDouble(), dy.toDouble())).toFloat()
        val dev = angle - 90f * round(angle / 90f)
        val prev = smoothedDeg
        val filtered = if (prev == null) dev else prev + 0.25f * (dev - prev)
        smoothedDeg = filtered

        val isLevel = abs(filtered) <= 1.2f
        if (isLevel && armedForHaptic) {
            armedForHaptic = false
            if (hapticsEnabled) onSnapHaptic()
        } else if (abs(filtered) >= 3.5f) {
            armedForHaptic = true
        }
        onUpdate(LevelReading(rollDegrees = filtered, isLevel = isLevel))
    }
}

/**
 * Lightweight gyroscope angular-velocity tracker (~15 Hz SENSOR_DELAY_UI) feeding handheld
 * camera shake magnitude (rad/s) into BurstPlanner without blocking or waking high-power sensors.
 */
internal class GyroMotionMonitor(
    context: Context,
    private val onAngularSpeed: (Double) -> Unit
) : SensorEventListener {
    private val sensors = context.getSystemService(SensorManager::class.java)
    private val gyro: Sensor? = sensors.getDefaultSensor(Sensor.TYPE_GYROSCOPE)
    private var active = false
    private var smoothedRadPerSec = 0.0

    fun setActive(enabled: Boolean) {
        if (enabled == active) return
        active = enabled
        if (enabled && gyro != null) {
            smoothedRadPerSec = 0.0
            sensors.registerListener(this, gyro, SensorManager.SENSOR_DELAY_UI)
        } else {
            sensors.unregisterListener(this)
            smoothedRadPerSec = 0.0
            onAngularSpeed(0.0)
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}

    override fun onSensorChanged(event: SensorEvent) {
        if (!active) return
        val wx = event.values[0].toDouble()
        val wy = event.values[1].toDouble()
        val wz = event.values[2].toDouble()
        val mag = kotlin.math.sqrt(wx * wx + wy * wy + wz * wz)
        if (!mag.isFinite()) return
        // Fast attack / smooth decay so brief hand shake triggers motion-freeze cleanly
        smoothedRadPerSec = if (mag > smoothedRadPerSec) {
            smoothedRadPerSec + 0.55 * (mag - smoothedRadPerSec)
        } else {
            smoothedRadPerSec + 0.22 * (mag - smoothedRadPerSec)
        }
        onAngularSpeed(smoothedRadPerSec)
    }
}
