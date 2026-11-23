package com.example.hoozz_play

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.IBinder
import android.provider.Settings
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.TextView
import kotlin.math.abs

/**
 * The "Voice Assistant is recording in the background" indicator.
 *
 * Used while the Voice Assistant page is in F (full) mode with the mic
 * session open and the PC link up. The foreground service (microphone
 * type, "recording in the background" notification) is started by the
 * Dart side while the app is still in the foreground — starting a
 * microphone-type foreground service from the background is a
 * SecurityException on Android 14+ (RECORD_AUDIO is a foreground-only
 * permission) — and it is what keeps the mic session alive in the
 * background on Android 9+ (without it the OS suspends background audio
 * capture). The small floating "VA" icon (default: top-right, over the
 * other apps — it can be dragged anywhere on the screen, and resets to
 * the default spot each time the overlay is shown again) is shown only
 * while the app is actually in the background and hidden on resume.
 * Both the icon and the notification open the app again when tapped
 * (for the icon: a tap without dragging).
 */
class VaRecordingOverlayService : Service() {

    companion object {
        private const val TAG = "VaOverlayService"
        private const val CHANNEL_ID = "va_recording"
        private const val NOTIFICATION_ID = 1

        const val ACTION_START = "com.example.hoozz_play.VA_START"
        const val ACTION_SHOW_ICON = "com.example.hoozz_play.VA_SHOW_ICON"
        const val ACTION_HIDE_ICON = "com.example.hoozz_play.VA_HIDE_ICON"

        private fun serviceIntent(context: Context, action: String): Intent =
            Intent(context, VaRecordingOverlayService::class.java)
                .setAction(action)

        /**
         * The overlay permission (SYSTEM_ALERT_WINDOW). Without it the
         * service is not started at all (no icon, no notification) and
         * the caller shows a hint.
         */
        fun overlayPermissionGranted(context: Context): Boolean {
            val app = context.applicationContext
            return Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                Settings.canDrawOverlays(app)
        }

        /**
         * Starts the foreground service (the "recording in the background"
         * notification, which keeps the mic session alive on Android 9+).
         * The floating icon is not part of this — it comes via [showIcon]
         * when the app actually goes to the background.
         *
         * Must be called while the app is in the foreground: starting a
         * microphone-type foreground service from the background is a
         * SecurityException on Android 14+ (RECORD_AUDIO is a
         * foreground-only permission).
         *
         * Returns false when the overlay permission is not granted.
         */
        fun start(context: Context): Boolean {
            val app = context.applicationContext
            if (!overlayPermissionGranted(app)) return false
            createChannel(app)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                app.startForegroundService(serviceIntent(app, ACTION_START))
            } else {
                app.startService(serviceIntent(app, ACTION_START))
            }
            return true
        }

        /**
         * Shows the floating "VA" icon. The service must be running (any
         * intent to it re-enters the foreground state, so a service the
         * OS killed in the background comes back to life correctly).
         */
        fun showIcon(context: Context) {
            context.startService(serviceIntent(context, ACTION_SHOW_ICON))
        }

        /** Hides the floating "VA" icon (the service keeps running). */
        fun hideIcon(context: Context) {
            context.startService(serviceIntent(context, ACTION_HIDE_ICON))
        }

        /** Stops the service entirely (icon + foreground state + notification). */
        fun stop(context: Context) {
            context.stopService(serviceIntent(context, ACTION_START))
        }

        private fun createChannel(app: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = app.getSystemService(NotificationManager::class.java)
            if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_ID,
                        "Voice Assistant recording",
                        NotificationManager.IMPORTANCE_LOW
                    ).apply {
                        description = "Shown while the Voice Assistant " +
                            "records in the background"
                    }
                )
            }
        }
    }

    private var windowManager: WindowManager? = null
    private var iconView: View? = null
    private var fgActive = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureForeground()
        when (intent?.action) {
            ACTION_SHOW_ICON -> showOverlay()
            ACTION_HIDE_ICON -> hideOverlay()
        }
        return START_NOT_STICKY
    }

    /**
     * Enters the foreground state (microphone type — required for
     * background mic capture on Android 9+). Runs on every intent, so a
     * service the OS killed in the background restarts as a proper
     * foreground service. A failure is logged, never thrown: the
     * indicator must not be able to crash the app (in that case the OS
     * simply suspends the mic session in the background).
     */
    private fun ensureForeground() {
        if (fgActive) return
        try {
            startForeground(NOTIFICATION_ID, buildNotification())
            fgActive = true
        } catch (e: Exception) {
            Log.e(TAG, "startForeground failed", e)
        }
    }

    private fun hideOverlay() {
        iconView?.let {
            try {
                windowManager?.removeView(it)
            } catch (e: Exception) {
                Log.e(TAG, "overlay remove failed", e)
            }
        }
        iconView = null
    }

    override fun onDestroy() {
        hideOverlay()
        windowManager = null
        fgActive = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        super.onDestroy()
    }

    /** The notification the foreground service carries (tap -> open the app). */
    private fun buildNotification(): Notification {
        val base = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return base
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("Voice Assistant")
            .setContentText("Recording in the background")
            .setContentIntent(pendingLaunch())
            .setOngoing(true)
            .build()
    }

    /** Re-opens the app: launching the main activity with NEW_TASK brings
     * the existing task (singleTop) back to the front. */
    private fun launchIntent(): Intent =
        Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    private fun pendingLaunch(): PendingIntent = PendingIntent.getActivity(
        this,
        0,
        launchIntent(),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    )

    /**
     * The floating "VA" icon: a cyan-ringed disc (the page's color family)
     * near the top-right below the status bar. FLAG_NOT_FOCUSABLE keeps it
     * from stealing input from the app underneath. The icon can be dragged
     * anywhere on the screen (clamped to the display; only the first finger
     * of a multi-touch gesture is tracked); a tap without
     * dragging opens the app, as before.
     */
    private fun showOverlay() {
        if (iconView != null) return
        val density = resources.displayMetrics.density
        val touchSlop = ViewConfiguration.get(this).scaledTouchSlop
        val view = TextView(this).apply {
            // A product glyph, like the page's HUD text — not localized.
            text = "VA"
            setTextColor(Color.parseColor("#35D6FF"))
            textSize = 16f
            typeface = Typeface.DEFAULT_BOLD
            gravity = Gravity.CENTER
            val disc = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.parseColor("#CC020509"))
                setStroke((2 * density).toInt(), Color.parseColor("#35D6FF"))
            }
            background = disc
            val pad = (10 * density).toInt()
            setPadding(pad, pad, pad, pad)
        }
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_SYSTEM_ALERT
        }
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = 0
            y = (28 * density).toInt()
        }
        var baseX = 0
        var baseY = 0
        var touchX = 0f
        var touchY = 0f
        var dragged = false
        var primary = MotionEvent.INVALID_POINTER_ID
        view.setOnTouchListener { _, event ->
            // Only the first finger drives the icon; a second finger landing
            // on it (e.g. a two-finger gesture on the app below) must not
            // yank the icon around.
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    primary = event.getPointerId(0)
                    baseX = params.x
                    baseY = params.y
                    touchX = event.rawX
                    touchY = event.rawY
                    dragged = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    if (event.getPointerId(event.actionIndex) != primary) {
                        return@setOnTouchListener true
                    }
                    val dx = (event.rawX - touchX).toInt()
                    val dy = (event.rawY - touchY).toInt()
                    if (!dragged && (abs(dx) > touchSlop || abs(dy) > touchSlop)) {
                        dragged = true
                    }
                    if (dragged) {
                        val metrics = resources.displayMetrics
                        params.x = (baseX + dx)
                            .coerceIn(0, metrics.widthPixels - view.width)
                        params.y = (baseY + dy)
                            .coerceIn(0, metrics.heightPixels - view.height)
                        windowManager?.updateViewLayout(view, params)
                    }
                    true
                }
                MotionEvent.ACTION_UP,
                MotionEvent.ACTION_POINTER_UP -> {
                    if (event.getPointerId(event.actionIndex) != primary) {
                        return@setOnTouchListener true
                    }
                    primary = MotionEvent.INVALID_POINTER_ID
                    // A tap (no drag) opens the app, like before.
                    if (!dragged) {
                        startActivity(launchIntent())
                    }
                    true
                }
                else -> false
            }
        }
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        wm.addView(view, params)
        windowManager = wm
        iconView = view
        // Default spot: top-right corner (needs the laid-out size).
        view.post {
            val metrics = resources.displayMetrics
            params.x = metrics.widthPixels - view.width - (16 * density).toInt()
            windowManager?.updateViewLayout(view, params)
        }
        Log.d(TAG, "overlay shown")
    }
}
