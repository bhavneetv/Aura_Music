package com.example.music_app

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Native Android bridge for Music Haptics:
 * 1. Low-latency VibrationEffect.Composition primitives (API 30+/31+) with gentle tactile scaling.
 * 2. Hardware-accelerated MediaExtractor + MediaCodec decoding to mono 16-bit PCM.
 */
class MusicHapticsPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var context: Context? = null
    private var channel: MethodChannel? = null
    private var vibrator: Vibrator? = null

    private var hasVibrator = false
    private var hasAmplitudeControl = false
    private var supportsLowTick = false
    private var supportsThud = false

    private val mainHandler = Handler(Looper.getMainLooper())
    private val decodeExecutor = Executors.newSingleThreadExecutor()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.example.music_app/music_haptics")
        channel?.setMethodCallHandler(this)
        initVibratorCapabilities()
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
        decodeExecutor.shutdown()
    }

    private fun initVibratorCapabilities() {
        val ctx = context ?: return
        vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val vm = ctx.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
            vm?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            ctx.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }

        val vib = vibrator ?: return
        hasVibrator = vib.hasVibrator()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            hasAmplitudeControl = vib.hasAmplitudeControl()
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                supportsLowTick = vib.areAllPrimitivesSupported(
                    VibrationEffect.Composition.PRIMITIVE_LOW_TICK
                )
            } catch (_: Exception) {
                supportsLowTick = false
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                supportsThud = vib.areAllPrimitivesSupported(
                    VibrationEffect.Composition.PRIMITIVE_THUD
                )
            } catch (_: Exception) {
                supportsThud = false
            }
        }
        Log.i(
            "MusicHapticsPlugin",
            "Capabilities: hasVibrator=$hasVibrator, hasAmplitudeControl=$hasAmplitudeControl, " +
                "supportsLowTick=$supportsLowTick, supportsThud=$supportsThud, sdk=${Build.VERSION.SDK_INT}"
        )
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getCapabilities" -> {
                result.success(
                    mapOf(
                        "hasVibrator" to hasVibrator,
                        "hasAmplitudeControl" to hasAmplitudeControl,
                        "supportsComposition" to (supportsLowTick || supportsThud),
                        "supportsLowTick" to supportsLowTick,
                        "supportsThud" to supportsThud,
                        "sdkInt" to Build.VERSION.SDK_INT
                    )
                )
            }

            "prepare" -> {
                // Android vibrator requires no warm-up session, return ready immediately.
                result.success(hasVibrator)
            }

            "playCompositionTransient" -> {
                val intensity = (call.argument<Double>("intensity") ?: 0.5).coerceIn(0.0, 1.0)
                val sharpness = (call.argument<Double>("sharpness") ?: 0.3).coerceIn(0.0, 1.0)
                val played = playCompositionTransient(intensity, sharpness)
                result.success(played)
            }

            "playCompositionContinuous" -> {
                val intensity = (call.argument<Double>("intensity") ?: 0.25).coerceIn(0.0, 1.0)
                val durationMs = (call.argument<Int>("durationMs") ?: 120).coerceIn(20, 1200)
                val played = playCompositionContinuous(intensity, durationMs)
                result.success(played)
            }

            "playOneShotMedia" -> {
                val durationMs = (call.argument<Int>("durationMs") ?: 36).coerceIn(12, 250)
                val amplitude = call.argument<Int>("amplitude") ?: -1
                val played = playOneShotMedia(durationMs.toLong(), amplitude)
                result.success(played)
            }

            "stop" -> {
                try {
                    vibrator?.cancel()
                } catch (_: Exception) {
                }
                result.success(null)
            }

            "decodeToMonoPcm" -> {
                val inputPath = call.argument<String>("inputPath")
                val outputPath = call.argument<String>("outputPath")
                val targetSampleRate = call.argument<Int>("targetSampleRate") ?: 22050
                if (inputPath.isNullOrBlank() || outputPath.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "inputPath and outputPath are required", null)
                    return
                }
                decodeExecutor.execute {
                    try {
                        val meta = decodeAudioToMonoPcm(inputPath, outputPath, targetSampleRate)
                        mainHandler.post { result.success(meta) }
                    } catch (e: Exception) {
                        mainHandler.post {
                            result.error("DECODE_ERROR", e.localizedMessage ?: "Audio decode failed", null)
                        }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun playCompositionTransient(intensity: Double, sharpness: Double): Boolean {
        val vib = vibrator ?: return false
        if (!hasVibrator || Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
        if (!supportsThud && !supportsLowTick) return false

        // Keep scale refined and tactile (never harsh 1.0 motor slam).
        val scale = (0.18f + intensity.toFloat() * 0.64f).coerceIn(0.15f, 0.85f)
        val composition = VibrationEffect.startComposition()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && supportsThud && sharpness < 0.45) {
            composition.addPrimitive(VibrationEffect.Composition.PRIMITIVE_THUD, scale)
        } else if (supportsLowTick) {
            composition.addPrimitive(VibrationEffect.Composition.PRIMITIVE_LOW_TICK, scale)
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && supportsThud) {
            composition.addPrimitive(VibrationEffect.Composition.PRIMITIVE_THUD, scale)
        } else {
            return false
        }

        vibrateEffect(vib, composition.compose())
        return true
    }

    private fun playCompositionContinuous(intensity: Double, durationMs: Int): Boolean {
        val vib = vibrator ?: return false
        if (!hasVibrator || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false

        // Subtle envelope for sustained low frequencies: soft attack, gentle hold, soft decay.
        if (!hasAmplitudeControl) return false
        val peakAmp = (18 + (intensity * 62.0)).roundToInt().coerceIn(14, 88)
        val attackAmp = max(10, (peakAmp * 0.55).roundToInt())
        val stepMs = max(20L, (durationMs / 3).toLong())
        val tailMs = max(20L, durationMs - (stepMs * 2))

        val timings = longArrayOf(stepMs, stepMs, tailMs)
        val amplitudes = intArrayOf(attackAmp, peakAmp, attackAmp)
        val effect = VibrationEffect.createWaveform(timings, amplitudes, -1)
        vibrateEffect(vib, effect)
        return true
    }

    private fun playOneShotMedia(durationMs: Long, amplitude: Int): Boolean {
        val vib = vibrator ?: return false
        if (!hasVibrator) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val amp = if (hasAmplitudeControl && amplitude in 1..255) {
                amplitude
            } else {
                VibrationEffect.DEFAULT_AMPLITUDE
            }
            vibrateEffect(vib, VibrationEffect.createOneShot(durationMs, amp))
        } else {
            @Suppress("DEPRECATION")
            vib.vibrate(durationMs)
        }
        return true
    }

    private fun vibrateEffect(vib: Vibrator, effect: VibrationEffect) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val attrs = VibrationAttributes.Builder()
                    .setUsage(VibrationAttributes.USAGE_MEDIA)
                    .build()
                vib.vibrate(effect, attrs)
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                @Suppress("DEPRECATION")
                val attrs = AudioAttributes.Builder()
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .build()
                @Suppress("DEPRECATION")
                vib.vibrate(effect, attrs)
            }
        } catch (_: Exception) {
        }
    }

    /**
     * Decodes any Android-supported audio file (AAC/MP4/M4A/MP3/etc.) into raw signed 16-bit
     * little-endian mono PCM at [targetSampleRate], streaming directly to disk in small chunks.
     */
    private fun decodeAudioToMonoPcm(
        inputPath: String,
        outputPath: String,
        targetSampleRate: Int
    ): Map<String, Any> {
        val inputFile = File(inputPath)
        if (!inputFile.exists() || inputFile.length() == 0L) {
            throw IllegalArgumentException("Input audio file missing or empty: $inputPath")
        }

        val extractor = MediaExtractor()
        extractor.setDataSource(inputPath)

        var audioTrackIndex = -1
        var inputFormat: MediaFormat? = null
        for (i in 0 until extractor.trackCount) {
            val fmt = extractor.getTrackFormat(i)
            val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
            if (mime.startsWith("audio/")) {
                audioTrackIndex = i
                inputFormat = fmt
                break
            }
        }

        if (audioTrackIndex < 0 || inputFormat == null) {
            extractor.release()
            throw IllegalStateException("No audio track found in $inputPath")
        }

        extractor.selectTrack(audioTrackIndex)
        val mime = inputFormat.getString(MediaFormat.KEY_MIME)!!
        val codec = MediaCodec.createDecoderByType(mime)
        codec.configure(inputFormat, null, null, 0)
        codec.start()

        val outputFile = File(outputPath)
        outputFile.parentFile?.mkdirs()

        var srcSampleRate = if (inputFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
            inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        } else {
            44100
        }
        var srcChannels = if (inputFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
            inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        } else {
            2
        }
        var pcmEncoding = AudioFormat.ENCODING_PCM_16BIT

        var totalOutputSamples = 0L
        var sawInputEOS = false
        var sawOutputEOS = false
        val bufferInfo = MediaCodec.BufferInfo()

        // Fractional resampling accumulator across decoded frames
        var resamplePos = 0.0
        var lastSample = 0.0
        var hasLastSample = false

        val outBuffer = ByteArray(16384)
        var outBufPos = 0

        BufferedOutputStream(FileOutputStream(outputFile), 32768).use { bos ->
            fun flushOutBuffer() {
                if (outBufPos > 0) {
                    bos.write(outBuffer, 0, outBufPos)
                    outBufPos = 0
                }
            }

            fun writeSampleInt16(sample: Int) {
                val clamped = sample.coerceIn(-32768, 32767)
                outBuffer[outBufPos++] = (clamped and 0xFF).toByte()
                outBuffer[outBufPos++] = ((clamped shr 8) and 0xFF).toByte()
                totalOutputSamples++
                if (outBufPos >= outBuffer.size - 2) {
                    flushOutBuffer()
                }
            }

            while (!sawOutputEOS) {
                if (!sawInputEOS) {
                    val inIdx = codec.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        val inBuf = codec.getInputBuffer(inIdx)
                        if (inBuf != null) {
                            val sampleSize = extractor.readSampleData(inBuf, 0)
                            if (sampleSize < 0) {
                                codec.queueInputBuffer(
                                    inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM
                                )
                                sawInputEOS = true
                            } else {
                                val pts = extractor.sampleTime
                                codec.queueInputBuffer(inIdx, 0, sampleSize, pts, 0)
                                extractor.advance()
                            }
                        }
                    }
                }

                val outIdx = codec.dequeueOutputBuffer(bufferInfo, 10_000)
                if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val outFmt = codec.outputFormat
                    if (outFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                        srcSampleRate = outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    }
                    if (outFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                        srcChannels = max(1, outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                        outFmt.containsKey(MediaFormat.KEY_PCM_ENCODING)
                    ) {
                        pcmEncoding = outFmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                    }
                } else if (outIdx >= 0) {
                    val outBuf = codec.getOutputBuffer(outIdx)
                    if (outBuf != null && bufferInfo.size > 0) {
                        outBuf.position(bufferInfo.offset)
                        outBuf.limit(bufferInfo.offset + bufferInfo.size)
                        outBuf.order(ByteOrder.LITTLE_ENDIAN)

                        val monoChunk = extractMonoDoubles(outBuf, srcChannels, pcmEncoding)
                        val step = srcSampleRate.toDouble() / targetSampleRate.toDouble()

                        if (monoChunk.isNotEmpty()) {
                            if (!hasLastSample) {
                                lastSample = monoChunk[0]
                                hasLastSample = true
                            }

                            var idx = resamplePos
                            while (idx < monoChunk.size) {
                                val i0 = idx.toInt()
                                val frac = idx - i0
                                val s0 = if (i0 == 0 && idx < 0) lastSample else monoChunk[i0]
                                val s1 = if (i0 + 1 < monoChunk.size) monoChunk[i0 + 1] else monoChunk[i0]
                                val interp = s0 + (s1 - s0) * frac
                                writeSampleInt16(interp.roundToInt())
                                idx += step
                            }
                            resamplePos = idx - monoChunk.size
                            lastSample = monoChunk[monoChunk.size - 1]
                        }
                    }

                    codec.releaseOutputBuffer(outIdx, false)
                    if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        sawOutputEOS = true
                    }
                }
            }

            flushOutBuffer()
        }

        try {
            codec.stop()
        } catch (_: Exception) {
        }
        codec.release()
        extractor.release()

        val durationMs = ((totalOutputSamples * 1000.0) / targetSampleRate).roundToInt()
        return mapOf(
            "sampleRate" to targetSampleRate,
            "sampleCount" to totalOutputSamples,
            "durationMs" to durationMs
        )
    }

    private fun extractMonoDoubles(
        buf: ByteBuffer,
        channels: Int,
        pcmEncoding: Int
    ): DoubleArray {
        val ch = max(1, channels)
        return if (pcmEncoding == AudioFormat.ENCODING_PCM_FLOAT) {
            val floatBuf = buf.asFloatBuffer()
            val frameCount = floatBuf.remaining() / ch
            val mono = DoubleArray(frameCount)
            for (i in 0 until frameCount) {
                var sum = 0.0
                for (c in 0 until ch) {
                    sum += floatBuf.get() * 32767.0
                }
                mono[i] = sum / ch
            }
            mono
        } else {
            val shortBuf = buf.asShortBuffer()
            val frameCount = shortBuf.remaining() / ch
            val mono = DoubleArray(frameCount)
            for (i in 0 until frameCount) {
                var sum = 0.0
                for (c in 0 until ch) {
                    sum += shortBuf.get().toDouble()
                }
                mono[i] = sum / ch
            }
            mono
        }
    }
}
