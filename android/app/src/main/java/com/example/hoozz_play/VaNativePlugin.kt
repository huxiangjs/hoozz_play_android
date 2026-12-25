package com.example.hoozz_play

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Native support for the Voice Assistant page (channel "hoozz.va_native").
 *
 * Two independent pieces, both driven from Dart:
 *
 *  VAD — a SileroVad instance (silero_vad.onnx from assets). Created
 *  lazily on vadInit (model load takes a while), destroyed on vadClose.
 *  vadProcess feeds one 1024-byte 16 kHz mono frame and returns the
 *  smoothed speech decision.
 *
 *  Player — a streaming AudioTrack (mono 16-bit) for playing back
 *  audio the PC sends over the encrypted link. playerInit starts it at
 *  the negotiated sample rate (playerWrite feeds PCM chunks, blocking
 *  until the buffer has room), playerStop/playerRelease tear it down.
 *
 * All VAD/control work runs on one single-thread executor (VAD frames keep
 * their order); player work runs on its OWN single-thread executor. The
 * split is load-bearing: playerWrite's AudioTrack.write blocks at real-time
 * pace once the track buffer is full, so during downlink playback the player
 * thread is occupied ~100% of the time — sharing one executor with
 * vadProcess starved the per-frame inference for seconds and froze the whole
 * uplink pipeline exactly while the bot was speaking (barge-in dead at every
 * sample rate; verified statically 2026-12-26). Neither executor runs on the
 * platform/UI thread, so the Dart side still never blocks.
 */
class VaNativePlugin(private val context: Context) :
    MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL_NAME = "hoozz.va_native"
        private const val TAG = "VaNativePlugin"

        // Default playback rate; playerInit overrides it with the rate
        // negotiated with the app/server.
        private const val PLAYER_SAMPLE_RATE = 16000
        private const val PLAYER_BUFFER_MS = 100

        fun registerWith(engine: FlutterEngine, context: Context) {
            MethodChannel(
                engine.dartExecutor.binaryMessenger,
                CHANNEL_NAME
            ).setMethodCallHandler(VaNativePlugin(context))
        }
    }

    private val executor = Executors.newSingleThreadExecutor()
    private val playerExecutor = Executors.newSingleThreadExecutor()
    private var vad: SileroVad? = null
    private var track: AudioTrack? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // ------------------------------ VAD
            "vadInit" -> executor.submit {
                try {
                    if (vad == null) {
                        vad = SileroVad(context.applicationContext)
                        Log.d(TAG, "VAD ready")
                    }
                    result.success(true)
                } catch (e: Exception) {
                    Log.e(TAG, "vadInit failed", e)
                    result.error("VadInitFailed", e.message, null)
                }
            }

            "vadClose" -> executor.submit {
                vad?.close()
                vad = null
                result.success(null)
            }

            "vadProcess" -> {
                val pcm = argsToBytes(call.arguments)
                val vad = this.vad
                if (pcm == null || vad == null) {
                    result.error("VadNotReady", "VAD is not initialized", null)
                    return
                }
                executor.submit {
                    try {
                        result.success(vad.isSpeech(pcm))
                    } catch (e: Exception) {
                        Log.e(TAG, "vadProcess failed", e)
                        result.error("VadProcessFailed", e.message, null)
                    }
                }
            }

            // ------------------------------ player
            "playerInit" -> {
                // The Dart side passes the negotiated sample rate (Hz);
                // fall back to the default when absent.
                val rate = (call.arguments as? Number)?.toInt()
                    ?: PLAYER_SAMPLE_RATE
                playerExecutor.submit {
                    try {
                        if (track == null) {
                            val minBuf = AudioTrack.getMinBufferSize(
                                rate,
                                AudioFormat.CHANNEL_OUT_MONO,
                                AudioFormat.ENCODING_PCM_16BIT
                            )
                            val minBytes = maxOf(
                                minBuf,
                                rate * 2 * PLAYER_BUFFER_MS / 1000
                            )
                            // AudioTrack rejects a buffer that isn't a whole
                            // number of frames: at 11025 Hz mono s16 the
                            // 100 ms figure above is 2205 B (odd) and the
                            // constructor throws "Invalid audio buffer
                            // size." (the other offered rates happen to give
                            // even buffers). Round up to a multiple of 4
                            // bytes — whole frames for mono/stereo 16-bit.
                            val bufBytes = (minBytes + 3) / 4 * 4
                            // The (attributes, format, ...) constructor is the
                            // API 21+ one; the Builder form needs API 26.
                            @Suppress("DEPRECATION")
                            track = AudioTrack(
                                AudioAttributes.Builder()
                                    .setUsage(AudioAttributes.USAGE_MEDIA)
                                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                                    .build(),
                                AudioFormat.Builder()
                                    .setSampleRate(rate)
                                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                    .build(),
                                bufBytes,
                                AudioTrack.MODE_STREAM,
                                0
                            ).apply { play() }
                            Log.d(TAG, "player ready (rate $rate, buffer ${bufBytes} B)")
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        Log.e(TAG, "playerInit failed", e)
                        result.error("PlayerInitFailed", e.message, null)
                    }
                }
            }

            "playerWrite" -> {
                val pcm = argsToBytes(call.arguments)
                if (pcm == null) {
                    result.error("BadArgs", "playerWrite needs a byte list", null)
                    return
                }
                playerExecutor.submit {
                    try {
                        val t = track
                        if (t == null) {
                            result.error("PlayerNotReady", "player not initialized", null)
                            return@submit
                        }
                        // Blocking write: paces the sender when the buffer
                        // is full (the link's receive loop back-pressures).
                        var off = 0
                        while (off < pcm.size) {
                            val written = t.write(pcm, off, pcm.size - off)
                            if (written <= 0) {
                                throw IllegalStateException(
                                    "AudioTrack.write returned $written"
                                )
                            }
                            off += written
                        }
                        result.success(null)
                    } catch (e: Exception) {
                        Log.e(TAG, "playerWrite failed", e)
                        result.error("PlayerWriteFailed", e.message, null)
                    }
                }
            }

            "playerStop" -> playerExecutor.submit {
                track?.let {
                    try {
                        it.pause()
                        it.flush()
                    } catch (e: Exception) {
                        Log.e(TAG, "playerStop failed", e)
                    }
                }
                result.success(null)
            }

            "playerRelease" -> playerExecutor.submit {
                track?.let {
                    try {
                        it.stop()
                        it.release()
                    } catch (e: Exception) {
                        Log.e(TAG, "playerRelease failed", e)
                    }
                }
                track = null
                result.success(null)
            }

            // ------------------------------ background overlay
            "overlayPermissionGranted" -> {
                result.success(
                    VaRecordingOverlayService.overlayPermissionGranted(context)
                )
            }

            "startRecordingService" -> executor.submit {
                try {
                    result.success(VaRecordingOverlayService.start(context))
                } catch (e: Exception) {
                    Log.e(TAG, "startRecordingService failed", e)
                    result.success(false)
                }
            }

            "showRecordingOverlayIcon" -> executor.submit {
                try {
                    VaRecordingOverlayService.showIcon(context)
                } catch (e: Exception) {
                    Log.e(TAG, "showRecordingOverlayIcon failed", e)
                }
                result.success(null)
            }

            "hideRecordingOverlayIcon" -> executor.submit {
                try {
                    VaRecordingOverlayService.hideIcon(context)
                } catch (e: Exception) {
                    Log.e(TAG, "hideRecordingOverlayIcon failed", e)
                }
                result.success(null)
            }

            "stopRecordingService" -> executor.submit {
                try {
                    VaRecordingOverlayService.stop(context)
                } catch (e: Exception) {
                    Log.e(TAG, "stopRecordingService failed", e)
                }
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    /**
     * Decodes a Dart byte payload into a [ByteArray]. A Dart [Uint8List]
     * crosses the platform channel as a `byte[]` (type code 8, "byte
     * array") under the StandardMethodCodec, while a plain Dart `List<int>`
     * arrives as a `List` of boxed ints — both are handled.
     */
    private fun argsToBytes(args: Any?): ByteArray? = when (args) {
        is ByteArray -> args
        is List<*> -> ByteArray(args.size) { (args[it] as Number).toInt().toByte() }
        else -> null
    }

    /** Releases everything; called when the Flutter engine is torn down. */
    fun dispose() {
        try {
            VaRecordingOverlayService.stop(context)
        } catch (e: Exception) {
            Log.e(TAG, "overlay stop on dispose failed", e)
        }
        executor.shutdown()
        playerExecutor.shutdown()
        try {
            if (!executor.awaitTermination(1, TimeUnit.SECONDS)) {
                executor.shutdownNow()
            }
        } catch (e: InterruptedException) {
            executor.shutdownNow()
        }
        try {
            vad?.close()
        } catch (e: Exception) {
            Log.e(TAG, "vad close on dispose failed", e)
        }
        vad = null
        try {
            track?.stop()
            track?.release()
        } catch (e: Exception) {
            Log.e(TAG, "release on dispose failed", e)
        }
        track = null
    }
}
