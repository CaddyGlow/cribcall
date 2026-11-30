package com.cribcall.cribcall

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.WindowManager
import io.flutter.plugin.common.MethodChannel

/** Only the blank light panel may appear above the keyguard. */
class ScreenLightActivity : Activity() {
    companion object {
        private var panel: ScreenLightActivity? = null
        private var owner: String? = null
        private var brightness = 0
        private var pending: MethodChannel.Result? = null
        private val handler = Handler(Looper.getMainLooper())
        private val timeout = Runnable {
            pending?.error("screen", "Android could not show the light. Open CribCall on the monitor and retry.", null)
            pending = null
            clear()
        }

        fun clear(session: String? = null) {
            if (session != null && owner != session) return
            handler.removeCallbacks(timeout)
            pending?.error("screen", "Screen light closed.", null)
            pending = null
            owner = null
            brightness = 0
            panel?.finish()
            panel = null
        }

        fun request(activity: Activity, session: String, level: Int?, reply: MethodChannel.Result) {
            if (level == null || level == 0) {
                if (level == 0) clear(session)
                reply.success(mapOf("max" to 100, "level" to if (panel?.hasWindowFocus() == true) brightness else 0))
                return
            }
            require(level in 1..100)
            check(pending == null) { "Screen light is opening." }
            owner = session
            brightness = level
            pending = reply
            handler.postDelayed(timeout, 4000)
            val current = panel
            if (current == null) {
                try {
                    activity.startActivity(Intent(activity, ScreenLightActivity::class.java))
                } catch (error: Exception) {
                    pending = null
                    clear()
                    throw error
                }
            } else {
                current.applyBrightness()
            }
        }
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        if (owner == null) { finish(); return }
        panel = this
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON or
            WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
        window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_FULLSCREEN or
            View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
        setContentView(View(this).apply {
            setBackgroundColor(Color.WHITE)
            contentDescription = "Screen light. Tap to turn off."
            setOnClickListener { clear() }
        })
        applyBrightness()
    }

    private fun applyBrightness() {
        window.attributes = window.attributes.apply { screenBrightness = brightness / 100f }
        if (hasWindowFocus()) {
            handler.removeCallbacks(timeout)
            pending?.success(mapOf("max" to 100, "level" to brightness))
            pending = null
        }
    }

    override fun onWindowFocusChanged(focus: Boolean) {
        super.onWindowFocusChanged(focus)
        if (focus && panel === this) applyBrightness()
    }

    override fun onStop() {
        if (panel === this) clear()
        super.onStop()
    }
}
