package com.cribcall.cribcall

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.*
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.*
import android.telephony.TelephonyManager
import io.flutter.plugin.common.MethodChannel

internal fun monitorStatus(context: Context, reply: MethodChannel.Result, includeGyro: Boolean) {
    val fields = mutableMapOf<String, Any>()
    val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
    if (battery != null) {
        val scale = battery.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
        val level = battery.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        if (scale > 0 && level >= 0) fields["battery"] = 100 * level / scale
        fields["plugged"] = battery.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0
    }
    val network = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    val caps = if (Build.VERSION.SDK_INT >= 23) network.getNetworkCapabilities(network.activeNetwork) else null
    fields["network"] = when {
        caps == null -> "Offline"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "Wi-Fi"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "Cellular"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "Ethernet"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "VPN"
        else -> "Other"
    }
    if (fields["network"] == "Wi-Fi") {
        val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        val connection = runCatching { wifi.connectionInfo }.getOrNull()
        connection?.rssi?.takeIf { it in -126..0 }?.let { fields["wifiDbm"] = it }
        if (includeGyro) {
            connection?.ssid?.takeUnless { it == WifiManager.UNKNOWN_SSID }?.removeSurrounding("\"")
                ?.takeIf { it.isNotEmpty() }?.let { fields["ssid"] = it }
            connection?.bssid?.takeUnless { it.isBlank() || it == "02:00:00:00:00:00" || it == "00:00:00:00:00:00" }
                ?.let { fields["bssid"] = it }
        }
    }
    val telephony = context.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager
    runCatching { telephony?.networkOperatorName }.getOrNull()?.takeIf { it.isNotBlank() }?.let { fields["carrier"] = it }
    if (Build.VERSION.SDK_INT >= 28) runCatching { telephony?.signalStrength?.level }.getOrNull()?.let { fields["cellLevel"] = it }
    if (!includeGyro) { reply.success(fields); return }
    val sensors = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    val gyro = sensors.getDefaultSensor(Sensor.TYPE_GYROSCOPE)
    if (gyro == null) { reply.success(fields); return }
    val handler = Handler(Looper.getMainLooper())
    var finished = false
    lateinit var listener: SensorEventListener
    val finish = Runnable {
        if (!finished) {
            finished = true
            sensors.unregisterListener(listener)
            reply.success(fields)
        }
    }
    listener = object : SensorEventListener {
        override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
        override fun onSensorChanged(event: SensorEvent) {
            fields["gyro"] = event.values.take(3).map { it.toDouble() }
            handler.removeCallbacks(finish)
            finish.run()
        }
    }
    if (sensors.registerListener(listener, gyro, SensorManager.SENSOR_DELAY_NORMAL, handler)) handler.postDelayed(finish, 1000)
    else finish.run()
}
