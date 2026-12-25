package com.example.hoozz_play

import android.content.Context
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.io.Closeable
import java.nio.FloatBuffer
import java.nio.LongBuffer

/**
 * Silero VAD (ONNX model, MIT license — see assets/silero_vad_LICENSE.txt).
 *
 * ---- Third-party code attribution ----
 * This class is a port of the reference implementation from
 *   https://github.com/gkonovalov/android-vad  (the "silero" module)
 * Copyright (c) 2023-2025 Georgiy Konovalov, released under the MIT
 * license. The model file (assets/silero_vad.onnx) comes from
 *   https://github.com/snakers4/silero-vad
 * Copyright (c) 2020-present Silero Team, MIT license (see
 * assets/silero_vad_LICENSE.txt). Inference runs on
 * com.microsoft.onnxruntime:onnxruntime-android (MIT).
 * --------------------------------------
 *
 * Ported and trimmed to the single configuration this app uses:
 * 16 kHz mono 16-bit PCM, 512-sample frames (= 1024 bytes = 32 ms),
 * NORMAL threshold. The model's LSTM state (h/c) is kept across frames, so
 * frames MUST be fed in order without gaps (the Dart side only feeds frames
 * while a connection is armed, which is fine: the state simply stays put).
 *
 * isSpeech() implements the same "continuous speech" smoothing as the
 * reference: a frame is reported as speech only after ~50 ms of consecutive
 * positive predictions, and speech ends only after ~300 ms of consecutive
 * negative predictions. That is what makes the uplink "choppy" by design
 * (speech segments with silence removed).
 *
 * Not thread-safe: feed frames from a single thread (the plugin uses a
 * dedicated single-thread executor).
 */
class SileroVad(context: Context) : Closeable {

    companion object {
        const val SAMPLE_RATE = 16000
        const val FRAME_SIZE = 512 // samples
        const val FRAME_BYTES = FRAME_SIZE * 2
        const val THRESHOLD = 0.5f // Mode.NORMAL
        // Energy gate (RMS in counts of 32768): a frame below this is forced
        // to silence. Measured on-device 2026-12-25/26: gated/dither silence
        // ~0-5, room noise ~40-60, speech >= several hundred.
        const val MIN_RMS = 100f
        const val SPEECH_MS = 50
        const val SILENCE_MS = 300
        const val MODEL_FILE = "silero_vad.onnx"

        // ms -> frames (same formula as the reference getFramesCount()).
        private fun framesCount(durationMs: Int): Int =
            durationMs / (FRAME_SIZE / (SAMPLE_RATE / 1000))

        private const val INPUT_INPUT = "input"
        private const val INPUT_SR = "sr"
        private const val INPUT_H = "h"
        private const val INPUT_C = "c"
        private const val OUTPUT_PROB = 0
        private const val OUTPUT_HN = 1
        private const val OUTPUT_CN = 2
    }

    private val env = OrtEnvironment.getEnvironment()
    private val session: OrtSession

    // LSTM hidden/cell state, carried across frames (shape 2x1x64 each).
    private var h = FloatArray(128)
    private var c = FloatArray(128)

    private var speechFramesCount = 0
    private var silenceFramesCount = 0
    private val maxSpeechFramesCount = framesCount(SPEECH_MS)
    private val maxSilenceFramesCount = framesCount(SILENCE_MS)

    init {
        val options = OrtSession.SessionOptions().apply {
            setIntraOpNumThreads(1)
            setInterOpNumThreads(1)
            setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
        }
        val model = context.assets.open(MODEL_FILE).use { it.readBytes() }
        session = env.createSession(model, options)
    }

    /**
     * Feeds one 1024-byte (512-sample) 16-bit LE mono PCM frame and returns
     * the smoothed speech decision.
     *
     * Inference runs on EVERY frame so the LSTM state (h/c) and the smoother
     * below stay in lockstep with the frame stream. The energy gate only
     * overrides the per-frame decision: a frame whose RMS stays below
     * [MIN_RMS] is forced to silence, which keeps dither clicks (and the
     * latch they induce) from sustaining a segment — the smoother sees
     * silence, so its 300 ms release closes any latched run. Skipping
     * inference on gated frames instead (an earlier Dart-side gate) froze
     * the smoother's speech counter, whose hysteresis then fired on the
     * first non-gated frame afterwards (verified on-device 2026-12-26:
     * 1-2 KB quiet fragments auto-generated in the pauses after speech).
     */
    fun isSpeech(pcm16le: ByteArray): Boolean {
        if (pcm16le.size != FRAME_BYTES) {
            throw IllegalArgumentException(
                "expected $FRAME_BYTES bytes, got ${pcm16le.size}"
            )
        }
        // Same conversion as the reference AudioUtils.toFloatArray(ByteArray).
        val audio = FloatArray(FRAME_SIZE) { i ->
            ((pcm16le[2 * i].toInt() and 0xFF) or
                (pcm16le[2 * i + 1].toInt() shl 8)) / 32767.0f
        }
        val isSpeechRaw = predict(audio)
        val isSpeech = if (rmsCounts(audio) < MIN_RMS) false else isSpeechRaw
        return isContinuousSpeech(isSpeech)
    }

    /** RMS of one frame in counts of 32768 (the scale [MIN_RMS] is measured in). */
    private fun rmsCounts(audio: FloatArray): Float {
        var sum = 0.0
        for (v in audio) {
            val s = v * 32767.0
            sum += s * s
        }
        return Math.sqrt(sum / audio.size).toFloat()
    }

    /** Smooths the per-frame decision (reference isContinuousSpeech()). */
    private fun isContinuousSpeech(isSpeech: Boolean): Boolean {
        if (isSpeech) {
            if (speechFramesCount <= maxSpeechFramesCount) speechFramesCount++
            if (speechFramesCount > maxSpeechFramesCount) {
                silenceFramesCount = 0
                return true
            }
        } else {
            if (silenceFramesCount <= maxSilenceFramesCount) silenceFramesCount++
            if (silenceFramesCount > maxSilenceFramesCount) {
                speechFramesCount = 0
                return false
            } else if (speechFramesCount > maxSpeechFramesCount) {
                return true
            }
        }
        return false
    }

    /** Runs one ONNX inference; returns the speech probability. */
    private fun predict(audioData: FloatArray): Boolean {
        val inputTensor = OnnxTensor.createTensor(
            env,
            FloatBuffer.wrap(audioData),
            longArrayOf(1, FRAME_SIZE.toLong())
        )
        val srTensor = OnnxTensor.createTensor(
            env,
            LongBuffer.wrap(longArrayOf(SAMPLE_RATE.toLong())),
            longArrayOf(1)
        )
        val hTensor = OnnxTensor.createTensor(
            env,
            FloatBuffer.wrap(h),
            longArrayOf(2, 1, 64)
        )
        val cTensor = OnnxTensor.createTensor(
            env,
            FloatBuffer.wrap(c),
            longArrayOf(2, 1, 64)
        )
        val inputs = mapOf(
            INPUT_INPUT to inputTensor,
            INPUT_SR to srTensor,
            INPUT_H to hTensor,
            INPUT_C to cTensor
        )
        return try {
            session.run(inputs).use { result ->
                // Probability: shape (1, 1) -> Array<FloatArray>.
                val prob = (result.get(OUTPUT_PROB).value as? Array<FloatArray>)
                    ?.getOrNull(0)?.getOrNull(0) ?: 0f
                // h / c: shape (2, 1, 64) -> jagged Array<Array<FloatArray>>.
                h = flattenArray(result.get(OUTPUT_HN).value as? Array<Array<FloatArray>>) ?: h
                c = flattenArray(result.get(OUTPUT_CN).value as? Array<Array<FloatArray>>) ?: c
                prob > THRESHOLD
            }
        } finally {
            inputTensor.close()
            srTensor.close()
            hTensor.close()
            cTensor.close()
        }
    }

    /**
     * Flattens the jagged ONNX output (shape 2x1x64) into a 128-float array.
     * Mirrors the reference implementation's flattenArray().
     */
    private fun flattenArray(array: Array<Array<FloatArray>>?): FloatArray? {
        return array?.flatten()?.flatMap { it.asIterable() }?.toFloatArray()
    }

    override fun close() {
        try {
            session.close()
        } finally {
            env.close()
        }
    }
}
