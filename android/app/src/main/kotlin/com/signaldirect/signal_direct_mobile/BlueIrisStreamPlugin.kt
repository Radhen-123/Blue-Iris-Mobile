package com.signaldirect.signal_direct_mobile

import android.content.ContentValues
import android.content.Context
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.Rect
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.MediaRecorder
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.view.Surface
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.BufferedInputStream
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

/**
 * Zero-copy Android Hardware Video Decoder Plugin for Blue Iris `/video/{cam}/2.0`.
 * Decodes Annex-B H.264 / HEVC directly into Flutter's GPU SurfaceProducer via MediaCodec
 * with 0 JNI pixel copies and automatic `/image/` compositor fallback for virtual cameras.
 */
class BlueIrisStreamPlugin(
    private val context: Context,
    private val textureRegistry: TextureRegistry,
    messenger: BinaryMessenger,
    private val requestMicPermission: ((Boolean) -> Unit) -> Unit
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    private val methodChannel = MethodChannel(messenger, "signal_direct/video_stream")
    private val eventChannel = EventChannel(messenger, "signal_direct/video_events")
    private val mainHandler = Handler(Looper.getMainLooper())
    private val nextId = AtomicInteger(1)
    private val streams = ConcurrentHashMap<Int, NativeHardwareStream>()
    private val audioPlayer = LiveAudioPlayer()
    private val talkbackStreamer = PushToTalkStreamer()

    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getMaxHardwareDecoders" -> {
                result.success(queryMaxHardwareDecoders())
            }
            "createStream" -> {
                val url = call.argument<String>("url") ?: ""
                val fallbackUrl = call.argument<String>("fallbackImageUrl") ?: ""
                val width = call.argument<Int>("width") ?: 1280
                val height = call.argument<Int>("height") ?: 720
                val userAgent = call.argument<String>("userAgent") ?: "Mozilla/5.0"

                val streamId = nextId.getAndIncrement()
                val producer = textureRegistry.createSurfaceProducer()
                val alignedW = (width.coerceIn(160, 3840) + 15) and 15.inv()
                val alignedH = (height.coerceIn(120, 2160) + 15) and 15.inv()
                producer.setSize(alignedW, alignedH)

                val stream = NativeHardwareStream(
                    streamId = streamId,
                    producer = producer,
                    initialUrl = url,
                    initialFallbackUrl = fallbackUrl,
                    initialWidth = width,
                    initialHeight = height,
                    userAgent = userAgent,
                    emitEvent = { payload -> emitEvent(payload) }
                )
                streams[streamId] = stream
                stream.start()

                result.success(mapOf("streamId" to streamId, "textureId" to producer.id()))
            }
            "updateStream" -> {
                val streamId = call.argument<Int>("streamId") ?: -1
                val url = call.argument<String>("url") ?: ""
                val fallbackUrl = call.argument<String>("fallbackImageUrl") ?: ""
                streams[streamId]?.updateUrls(url, fallbackUrl)
                result.success(null)
            }
            "disposeStream" -> {
                val streamId = call.argument<Int>("streamId") ?: -1
                streams.remove(streamId)?.dispose()
                result.success(null)
            }
            "disposeAllStreams" -> {
                disposeAll()
                result.success(null)
            }
            "startAudioListen" -> {
                val url = call.argument<String>("url") ?: ""
                val userAgent = call.argument<String>("userAgent") ?: "Mozilla/5.0"
                audioPlayer.start(url, userAgent)
                result.success(true)
            }
            "stopAudioListen" -> {
                audioPlayer.stop()
                result.success(null)
            }
            "startTalkback" -> {
                val url = call.argument<String>("url") ?: ""
                val userAgent = call.argument<String>("userAgent") ?: "Mozilla/5.0"
                requestMicPermission { granted ->
                    if (!granted) {
                        result.success("denied")
                    } else {
                        val started = talkbackStreamer.start(url, userAgent)
                        result.success(if (started) "ok" else "error")
                    }
                }
            }
            "stopTalkback" -> {
                talkbackStreamer.stop()
                result.success(null)
            }
            "saveImageToGallery" -> {
                val bytes = call.argument<ByteArray>("bytes")
                val fileName = call.argument<String>("fileName") ?: "snapshot_${System.currentTimeMillis()}.jpg"
                if (bytes == null || bytes.isEmpty()) {
                    result.success(false)
                } else {
                    val saved = saveJpegToGallery(bytes, fileName)
                    result.success(saved)
                }
            }
            "saveVideoToGallery" -> {
                val filePath = call.argument<String>("filePath") ?: ""
                val fileName = call.argument<String>("fileName") ?: "clip_${System.currentTimeMillis()}.mp4"
                if (filePath.isEmpty()) {
                    result.success(false)
                } else {
                    val saved = saveMp4ToGallery(filePath, fileName)
                    result.success(saved)
                }
            }
            else -> result.notImplemented()
        }
    }

    fun disposeAll() {
        audioPlayer.stop()
        talkbackStreamer.stop()
        val all = streams.values.toList()
        streams.clear()
        for (s in all) s.dispose()
    }

    private fun emitEvent(map: Map<String, Any>) {
        mainHandler.post {
            eventSink?.success(map)
        }
    }

    private fun saveJpegToGallery(bytes: ByteArray, fileName: String): Boolean {
        return try {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
                put(MediaStore.Images.Media.MIME_TYPE, "image/jpeg")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/Signal Direct")
                    put(MediaStore.Images.Media.IS_PENDING, 1)
                }
            }
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values) ?: return false
            resolver.openOutputStream(uri)?.use { out ->
                out.write(bytes)
                out.flush()
            } ?: return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun saveMp4ToGallery(filePath: String, fileName: String): Boolean {
        return try {
            val srcFile = File(filePath)
            if (!srcFile.exists() || srcFile.length() == 0L) return false
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Video.Media.DISPLAY_NAME, fileName)
                put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    put(MediaStore.Video.Media.RELATIVE_PATH, "${Environment.DIRECTORY_MOVIES}/Signal Direct")
                    put(MediaStore.Video.Media.IS_PENDING, 1)
                }
            }
            val uri = resolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, values) ?: return false
            resolver.openOutputStream(uri)?.use { out ->
                FileInputStream(srcFile).use { input ->
                    input.copyTo(out, bufferSize = 32 * 1024)
                }
                out.flush()
            } ?: return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.Video.Media.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun queryMaxHardwareDecoders(): Int {
        return try {
            val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            var best = 8
            for (info in list.codecInfos) {
                if (info.isEncoder) continue
                val name = info.name.lowercase()
                if (name.startsWith("omx.google.") || name.startsWith("c2.android.")) continue
                if (info.supportedTypes.any { it.equals("video/avc", ignoreCase = true) }) {
                    val caps = info.getCapabilitiesForType("video/avc")
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && caps.maxSupportedInstances > 0) {
                        best = caps.maxSupportedInstances.coerceIn(4, 16)
                        break
                    }
                }
            }
            best
        } catch (_: Throwable) {
            8
        }
    }

    private class NativeHardwareStream(
        private val streamId: Int,
        private val producer: TextureRegistry.SurfaceProducer,
        initialUrl: String,
        initialFallbackUrl: String,
        private val initialWidth: Int,
        private val initialHeight: Int,
        private val userAgent: String,
        private val emitEvent: (Map<String, Any>) -> Unit
    ) {
        private val executor = Executors.newSingleThreadExecutor()
        private val disposed = AtomicBoolean(false)
        private val restartRequested = AtomicBoolean(false)

        @Volatile private var currentUrl: String = initialUrl
        @Volatile private var currentFallbackUrl: String = initialFallbackUrl
        @Volatile private var activeConnection: HttpURLConnection? = null

        fun start() {
            executor.execute { runLoop() }
        }

        fun updateUrls(url: String, fallbackUrl: String) {
            if (disposed.get()) return
            if (url == currentUrl && fallbackUrl == currentFallbackUrl) return
            currentUrl = url
            currentFallbackUrl = fallbackUrl
            restartRequested.set(true)
            try { activeConnection?.disconnect() } catch (_: Throwable) {}
        }

        fun dispose() {
            if (!disposed.compareAndSet(false, true)) return
            try { activeConnection?.disconnect() } catch (_: Throwable) {}
            executor.shutdownNow()
            try { producer.release() } catch (_: Throwable) {}
        }

        private fun runLoop() {
            var backoffMs = 800L
            var everRenderedFrame = false
            while (!disposed.get()) {
                restartRequested.set(false)
                val url = currentUrl
                if (url.isEmpty()) {
                    sleepQuiet(400)
                    continue
                }

                // Only show "Connecting..." before the first frame has ever rendered on live streams;
                // on /time/ timeline seeks, always show "Seeking..." until the new seek's first frame arrives.
                val isTimeline = url.contains("/time/")
                if (!everRenderedFrame || isTimeline) {
                    emitEvent(mapOf("streamId" to streamId, "type" to "status", "status" to if (isTimeline) "Seeking…" else "Connecting…"))
                }
                val (gotFrame, useCompositor) = streamBinaryVideoOnce(url)
                if (gotFrame) everRenderedFrame = true

                if (disposed.get()) break
                if (restartRequested.get()) {
                    backoffMs = 800L
                    continue
                }

                // For /time/ recorded playback: NEVER loop the same `pos=` URL forever after EOF!
                // Notify Flutter ("eof") and wait cleanly until the user seeks or closes playback.
                if (isTimeline) {
                    emitEvent(mapOf("streamId" to streamId, "type" to "eof"))
                    while (!disposed.get() && !restartRequested.get()) {
                        sleepQuiet(120)
                    }
                    backoffMs = 800L
                    continue
                }

                if (useCompositor && currentFallbackUrl.isNotEmpty()) {
                    streamCompositorImagesLoop()
                    everRenderedFrame = true
                    continue
                }

                backoffMs = if (gotFrame) 1000L else (backoffMs * 2).coerceAtMost(10_000L)
                sleepQuiet(backoffMs)
            }
        }

        private fun streamBinaryVideoOnce(urlStr: String): Pair<Boolean, Boolean> {
            var conn: HttpURLConnection? = null
            var codec: MediaCodec? = null
            var audioTrack: AudioTrack? = null
            var aacCodec: MediaCodec? = null
            val aacBufInfo = MediaCodec.BufferInfo()
            var gotFrame = false
            var switchToCompositor = false

            try {
                conn = openConnection(urlStr, readTimeoutMs = 4500)
                activeConnection = conn
                val code = conn.responseCode
                if (code == 302 || code == 303 || code == 401 || code == 403) {
                    emitEvent(mapOf("streamId" to streamId, "type" to "authExpired"))
                    return Pair(false, false)
                }
                if (code !in 200..299) {
                    return Pair(false, true)
                }

                val input = BufferedInputStream(conn.inputStream, 16384)
                val startHdr = ByteArray(6)
                readExact(input, startHdr, 6)
                if (startHdr[0] == '<'.code.toByte()) {
                    emitEvent(mapOf("streamId" to streamId, "type" to "authExpired"))
                    return Pair(false, false)
                }
                if (startHdr[0] != 'b'.code.toByte() || startHdr[1] != 'l'.code.toByte() ||
                    startHdr[2] != 'u'.code.toByte() || startHdr[3] != 'e'.code.toByte()
                ) {
                    return Pair(false, true)
                }

                var mime = MediaFormat.MIMETYPE_VIDEO_AVC
                var streamAudioSampleRate = 8000
                var streamAudioChannels = 1
                val hdrLen = startHdr[5].toInt() and 0xFF
                if (hdrLen > 0) {
                    val infoHdr = ByteArray(hdrLen)
                    readExact(input, infoHdr, hdrLen)
                    if (hdrLen >= 14) {
                        val sr = ((infoHdr[8].toInt() and 0xFF) shl 24) or
                            ((infoHdr[9].toInt() and 0xFF) shl 16) or
                            ((infoHdr[10].toInt() and 0xFF) shl 8) or
                            (infoHdr[11].toInt() and 0xFF)
                        if (sr in 8000..48000) streamAudioSampleRate = sr
                        val ch = infoHdr[12].toInt() and 0xFF
                        if (ch in 1..2) streamAudioChannels = ch
                    }
                    if (hdrLen >= 20) {
                        val fourcc = String(infoHdr, 16, 4, Charsets.US_ASCII).uppercase()
                        if (fourcc == "HEVC" || fourcc == "H265" || fourcc == "HVC1") {
                            mime = MediaFormat.MIMETYPE_VIDEO_HEVC
                        } else if (fourcc == "JPEG" || fourcc == "MJPG") {
                            return Pair(false, true)
                        }
                    }
                }
                val streamAudioEnabled = urlStr.contains("audio=1")
                var audioBuf = ByteArray(8192)

                val blockHdr = ByteArray(5)
                val videoHdr = ByteArray(18)
                val audioHdr = ByteArray(4)
                val statusLen = ByteArray(1)
                val statusPayload = ByteArray(256)
                var packetBuf = ByteArray(64 * 1024)
                val bufferInfo = MediaCodec.BufferInfo()
                val openedAt = System.currentTimeMillis()
                var lastTelemetry = -1
                var sawConfigNal = false
                val isHevcStream = (mime == MediaFormat.MIMETYPE_VIDEO_HEVC)
                val isTimelineStream = urlStr.contains("/time/")
                val speedScale = parseSpeedScale(urlStr)
                var anchorFrameUtcMs = 0L
                var anchorWallMs = 0L
                var lastReportedUtcWallMs = 0L

                while (!disposed.get() && !restartRequested.get()) {
                    readExact(input, blockHdr, 5)
                    if (blockHdr[0] != 'B'.code.toByte() || blockHdr[1] != 'l'.code.toByte() ||
                        blockHdr[2] != 'u'.code.toByte() || blockHdr[3] != 'e'.code.toByte()
                    ) {
                        break
                    }

                    when (blockHdr[4].toInt() and 0xFF) {
                        0 -> { // Video NAL packet
                            readExact(input, videoHdr, 18)
                            val frameUtcMs = readLongLE(videoHdr, 6)
                            val hasValidUtc = frameUtcMs in 946_684_800_000L..4_102_444_800_000L
                            val rawSize = readIntBE(videoHdr, 14)
                            if (rawSize <= 0 || rawSize > 16_000_000) break
                            if (packetBuf.size < rawSize) {
                                packetBuf = ByteArray(maxOf(rawSize, packetBuf.size * 2))
                            }
                            readExact(input, packetBuf, rawSize)

                            // Wait for initial SPS/PPS (or VPS/SPS/PPS for HEVC) before feeding slices
                            // to prevent MediaCodec 'non-existing PPS 0 referenced' startup errors.
                            if (!sawConfigNal) {
                                if (containsCodecConfigNal(packetBuf, rawSize, isHevcStream)) {
                                    sawConfigNal = true
                                } else {
                                    continue
                                }
                            }

                            // Smooth real-time frame pacing on /time/ recorded playback streams so Blue Iris
                            // packet bursts render smoothly at 1x/2x/4x/8x instead of flashing & freezing.
                            if (isTimelineStream && hasValidUtc) {
                                val nowMs = System.currentTimeMillis()
                                if (anchorFrameUtcMs == 0L || kotlin.math.abs(frameUtcMs - anchorFrameUtcMs) > 4000L) {
                                    anchorFrameUtcMs = frameUtcMs
                                    anchorWallMs = nowMs
                                } else {
                                    val expectedWallMs = anchorWallMs + ((frameUtcMs - anchorFrameUtcMs) / speedScale).toLong()
                                    val waitMs = expectedWallMs - nowMs
                                    if (waitMs in 2L..320L) {
                                        sleepQuiet(waitMs)
                                    } else if (waitMs > 320L || waitMs < -600L) {
                                        anchorFrameUtcMs = frameUtcMs
                                        anchorWallMs = System.currentTimeMillis()
                                    }
                                }
                            }

                            // Lazy-create MediaCodec ONLY when real video NALs arrive (keeps Surface untouched for virtual status pages!)
                            // Use safe <=1280x720 initial format so 180-deg 4K panoramic cameras never fail configure() on emulators/phones.
                            if (codec == null) {
                                try {
                                    val c = MediaCodec.createDecoderByType(mime)
                                    val safeW = (initialWidth.coerceIn(320, 1280) + 15) and 15.inv()
                                    val safeH = (initialHeight.coerceIn(192, 720) + 15) and 15.inv()
                                    val fmt = MediaFormat.createVideoFormat(mime, safeW, safeH)
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                        fmt.setInteger(MediaFormat.KEY_PRIORITY, 0) // Realtime decode priority
                                    }
                                    // Omit KEY_LOW_LATENCY=1: it causes horizontal yellow/green/blue chroma band
                                    // corruption on Android hardware & emulator H.264 decoders.
                                    c.configure(fmt, producer.surface, null, 0)
                                    c.start()
                                    codec = c
                                } catch (_: Throwable) {
                                    // Hardware decoder rejected format/resolution — cleanly fall back to /image/ compositor
                                    switchToCompositor = true
                                    break
                                }
                            }

                            val activeCodec = codec!!
                            // NEVER silently drop an H.264/HEVC packet when input buffers are temporarily full:
                            // drain output buffers and wait cleanly for an input slot (prevents P-frame corruption/flicker!).
                            var queued = false
                            while (!queued && !disposed.get() && !restartRequested.get()) {
                                val inIdx = activeCodec.dequeueInputBuffer(15_000)
                                if (inIdx >= 0) {
                                    val inBuf: ByteBuffer? = activeCodec.getInputBuffer(inIdx)
                                    inBuf?.clear()
                                    inBuf?.put(packetBuf, 0, rawSize)
                                    val ptsUs = if (hasValidUtc) frameUtcMs * 1000L else (System.nanoTime() / 1000L)
                                    activeCodec.queueInputBuffer(inIdx, 0, rawSize, ptsUs, 0)
                                    queued = true
                                }

                                var outIdx = activeCodec.dequeueOutputBuffer(bufferInfo, 0)
                                while (outIdx >= 0 || outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                                    if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                                        val outFmt = activeCodec.outputFormat
                                        val cropW = if (outFmt.containsKey("crop-right") && outFmt.containsKey("crop-left")) {
                                            outFmt.getInteger("crop-right") - outFmt.getInteger("crop-left") + 1
                                        } else {
                                            outFmt.getInteger(MediaFormat.KEY_WIDTH)
                                        }
                                        val cropH = if (outFmt.containsKey("crop-bottom") && outFmt.containsKey("crop-top")) {
                                            outFmt.getInteger("crop-bottom") - outFmt.getInteger("crop-top") + 1
                                        } else {
                                            outFmt.getInteger(MediaFormat.KEY_HEIGHT)
                                        }
                                        // NOTE: Do NOT call producer.setSize() while MediaCodec owns the Surface!
                                        // MediaCodec sizes the ANativeWindow buffer queue directly; calling setSize()
                                        // mid-stream reallocates the queue and causes purple/green YUV stride corruption.
                                        if (cropW >= 64 && cropH >= 64) {
                                            emitEvent(mapOf("streamId" to streamId, "type" to "frameSize", "width" to cropW, "height" to cropH))
                                        }
                                    } else if (outIdx >= 0) {
                                        // Zero-copy GPU Surface render!
                                        activeCodec.releaseOutputBuffer(outIdx, true)
                                        if (!gotFrame) {
                                            gotFrame = true
                                            conn.readTimeout = 15000
                                            emitEvent(mapOf("streamId" to streamId, "type" to "status", "status" to "Live"))
                                        }
                                        if (isTimelineStream) {
                                            val renderedUtcMs = bufferInfo.presentationTimeUs / 1000L
                                            if (renderedUtcMs in 946_684_800_000L..4_102_444_800_000L) {
                                                val nowW = System.currentTimeMillis()
                                                if (nowW - lastReportedUtcWallMs >= 200L) {
                                                    lastReportedUtcWallMs = nowW
                                                    emitEvent(mapOf("streamId" to streamId, "type" to "frameUtc", "utcMs" to renderedUtcMs))
                                                }
                                            }
                                        }
                                    }
                                    outIdx = activeCodec.dequeueOutputBuffer(bufferInfo, 0)
                                }
                            }
                        }
                        1 -> { // Embedded Audio block (recorded /time/ & live stream audio when audio=1)
                            readExact(input, audioHdr, 4)
                            val audioBytes = readIntBE(audioHdr, 0)
                            if (audioBytes < 0 || audioBytes > 2_000_000) break
                            if (audioBytes > 0) {
                                if (!streamAudioEnabled) {
                                    skipExact(input, audioBytes)
                                } else {
                                    if (audioBuf.size < audioBytes) audioBuf = ByteArray(audioBytes)
                                    readExact(input, audioBuf, audioBytes)
                                    val isAdtsAac = audioBytes >= 7 &&
                                        (audioBuf[0].toInt() and 0xFF) == 0xFF &&
                                        (audioBuf[1].toInt() and 0xF0) == 0xF0

                                    if (isAdtsAac) {
                                        val adtsSrIdx = (audioBuf[2].toInt() and 0x3C) shr 2
                                        val adtsSrTable = intArrayOf(96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350)
                                        val sr = if (adtsSrIdx in adtsSrTable.indices) adtsSrTable[adtsSrIdx] else streamAudioSampleRate
                                        val ch = ((((audioBuf[2].toInt() and 0x01) shl 2) or ((audioBuf[3].toInt() and 0xC0) shr 6))).coerceIn(1, 2)
                                        if (aacCodec == null) {
                                            try {
                                                val ac = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
                                                val afmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sr, ch)
                                                afmt.setInteger(MediaFormat.KEY_IS_ADTS, 1)
                                                val profile = ((audioBuf[2].toInt() and 0xC0) shr 6) + 1
                                                val csd0 = byteArrayOf(
                                                    ((profile shl 3) or (adtsSrIdx shr 1)).toByte(),
                                                    (((adtsSrIdx and 1) shl 7) or (ch shl 3)).toByte()
                                                )
                                                afmt.setByteBuffer("csd-0", ByteBuffer.wrap(csd0))
                                                ac.configure(afmt, null, null, 0)
                                                ac.start()
                                                aacCodec = ac
                                            } catch (_: Throwable) {}
                                        }
                                        val ac = aacCodec
                                        if (ac != null) {
                                            val inI = ac.dequeueInputBuffer(5000)
                                            if (inI >= 0) {
                                                val ib = ac.getInputBuffer(inI)
                                                ib?.clear()
                                                ib?.put(audioBuf, 0, audioBytes)
                                                ac.queueInputBuffer(inI, 0, audioBytes, System.nanoTime() / 1000L, 0)
                                            }
                                            var outI = ac.dequeueOutputBuffer(aacBufInfo, 0)
                                            while (outI >= 0) {
                                                val ob = ac.getOutputBuffer(outI)
                                                if (ob != null && aacBufInfo.size > 0) {
                                                    if (audioTrack == null) {
                                                        audioTrack = createStreamAudioTrack(sr, ch)
                                                    }
                                                    val pcm = ByteArray(aacBufInfo.size)
                                                    ob.position(aacBufInfo.offset)
                                                    ob.get(pcm)
                                                    audioTrack?.write(pcm, 0, pcm.size, AudioTrack.WRITE_NON_BLOCKING)
                                                }
                                                ac.releaseOutputBuffer(outI, false)
                                                outI = ac.dequeueOutputBuffer(aacBufInfo, 0)
                                            }
                                        }
                                    } else {
                                        // Raw 16-bit LE PCM from Blue Iris (non-blocking so audio never stalls video!)
                                        if (audioTrack == null) {
                                            audioTrack = createStreamAudioTrack(streamAudioSampleRate, streamAudioChannels)
                                        }
                                        audioTrack?.write(audioBuf, 0, audioBytes, AudioTrack.WRITE_NON_BLOCKING)
                                    }
                                }
                            }
                        }
                        2 -> { // Status & Telemetry flags (exact Blue Iris protocol: [0]=Rec, [1]=Motion, [3]=Triggered)
                            readExact(input, statusLen, 1)
                            val rem = (statusLen[0].toInt() and 0xFF) - 6
                            if (rem < 0) break
                            if (rem > 0) {
                                readExact(input, statusPayload, rem.coerceAtMost(statusPayload.size))
                                if (rem >= 5) {
                                    val isRec = statusPayload[0].toInt() != 0
                                    val isMotion = statusPayload[1].toInt() != 0
                                    val isTrig = statusPayload[3].toInt() != 0
                                    val packed = (if (isRec) 1 else 0) or (if (isMotion) 2 else 0) or (if (isTrig) 4 else 0)
                                    if (packed != lastTelemetry) {
                                        lastTelemetry = packed
                                        emitEvent(
                                            mapOf(
                                                "streamId" to streamId,
                                                "type" to "telemetry",
                                                "rec" to isRec,
                                                "motion" to isMotion,
                                                "triggered" to isTrig
                                            )
                                        )
                                    }
                                }
                            }
                            if (!gotFrame && System.currentTimeMillis() - openedAt > 3500L) {
                                switchToCompositor = true
                                break
                            }
                        }
                        4 -> break // EOF
                        else -> break
                    }
                }
            } catch (_: Throwable) {
                // If no binary video frame arrived (e.g. virtual X-401 status page timeout or unsupported codec),
                // immediately fall back to Blue Iris's /image/{cam} compositor feed!
                if (!gotFrame && !disposed.get() && !restartRequested.get()) {
                    switchToCompositor = true
                }
            } finally {
                try { codec?.stop() } catch (_: Throwable) {}
                try { codec?.release() } catch (_: Throwable) {}
                try { aacCodec?.stop() } catch (_: Throwable) {}
                try { aacCodec?.release() } catch (_: Throwable) {}
                try { audioTrack?.pause() } catch (_: Throwable) {}
                try { audioTrack?.release() } catch (_: Throwable) {}
                try { conn?.disconnect() } catch (_: Throwable) {}
                activeConnection = null
            }
            return Pair(gotFrame, switchToCompositor)
        }

        private fun streamCompositorImagesLoop() {
            var gotAny = false
            while (!disposed.get() && !restartRequested.get()) {
                val startMs = System.currentTimeMillis()
                var conn: HttpURLConnection? = null
                try {
                    val imgUrl = "${currentFallbackUrl}&_t=$startMs"
                    conn = openConnection(imgUrl)
                    activeConnection = conn
                    if (conn.responseCode !in 200..299) break
                    val bytes = conn.inputStream.readBytes()
                    val bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
                    if (bmp != null) {
                        producer.setSize(bmp.width, bmp.height)
                        val surface = producer.surface
                        val canvas = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            surface.lockHardwareCanvas()
                        } else {
                            surface.lockCanvas(null)
                        }
                        try {
                            canvas.drawColor(Color.BLACK)
                            canvas.drawBitmap(bmp, null, Rect(0, 0, canvas.width, canvas.height), null)
                        } finally {
                            surface.unlockCanvasAndPost(canvas)
                        }
                        if (!gotAny) {
                            gotAny = true
                            emitEvent(mapOf("streamId" to streamId, "type" to "frameSize", "width" to bmp.width, "height" to bmp.height))
                            emitEvent(mapOf("streamId" to streamId, "type" to "status", "status" to "Live"))
                        }
                        bmp.recycle()
                    }
                } catch (_: Throwable) {
                    break
                } finally {
                    try { conn?.disconnect() } catch (_: Throwable) {}
                    activeConnection = null
                }
                val elapsed = System.currentTimeMillis() - startMs
                sleepQuiet((950L - elapsed).coerceIn(150L, 950L))
            }
        }

        private fun openConnection(urlStr: String, readTimeoutMs: Int = 15000): HttpURLConnection {
            val url = URL(urlStr)
            val conn = url.openConnection() as HttpURLConnection
            if (conn is HttpsURLConnection) {
                conn.sslSocketFactory = trustAllSslSocketFactory
                conn.hostnameVerifier = HostnameVerifier { _, _ -> true }
            }
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 5000
            conn.readTimeout = readTimeoutMs
            conn.setRequestProperty("User-Agent", userAgent)
            conn.setRequestProperty("Accept", "*/*")
            conn.setRequestProperty("Connection", "close")
            conn.connect()
            return conn
        }

        private fun readExact(input: InputStream, buf: ByteArray, count: Int) {
            var off = 0
            while (off < count) {
                val n = input.read(buf, off, count - off)
                if (n <= 0) throw EOFException()
                off += n
            }
        }

        private fun skipExact(input: InputStream, count: Int) {
            var rem = count.toLong()
            while (rem > 0) {
                val n = input.skip(rem)
                if (n <= 0) {
                    if (input.read() < 0) throw EOFException()
                    rem--
                } else {
                    rem -= n
                }
            }
        }

        private fun readIntBE(b: ByteArray, off: Int): Int {
            return ((b[off].toInt() and 0xFF) shl 24) or
                ((b[off + 1].toInt() and 0xFF) shl 16) or
                ((b[off + 2].toInt() and 0xFF) shl 8) or
                (b[off + 3].toInt() and 0xFF)
        }

        private fun readLongLE(b: ByteArray, off: Int): Long {
            var v = 0L
            for (i in 0 until 8) {
                v = v or ((b[off + i].toLong() and 0xFFL) shl (i * 8))
            }
            return v
        }

        private fun createStreamAudioTrack(sampleRate: Int, channels: Int): AudioTrack? {
            return try {
                val chMask = if (channels == 2) AudioFormat.CHANNEL_OUT_STEREO else AudioFormat.CHANNEL_OUT_MONO
                val minBuf = AudioTrack.getMinBufferSize(sampleRate, chMask, AudioFormat.ENCODING_PCM_16BIT)
                    .coerceAtLeast(4096)
                val bufSize = maxOf(minBuf * 4, 16384) // Generous jitter buffer prevents crackle/drops on bursts
                AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                            .build()
                    )
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(sampleRate)
                            .setChannelMask(chMask)
                            .build()
                    )
                    .setBufferSizeInBytes(bufSize)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
                    .also { it.play() }
            } catch (_: Throwable) {
                null
            }
        }

        private fun parseSpeedScale(url: String): Double {
            val idx = url.indexOf("speed=")
            if (idx < 0) return 1.0
            val start = idx + 6
            var end = start
            while (end < url.length && url[end].isDigit()) end++
            val pct = url.substring(start, end).toIntOrNull() ?: 100
            return (pct.coerceIn(50, 800)) / 100.0
        }

        private fun containsCodecConfigNal(buf: ByteArray, len: Int, isHevc: Boolean): Boolean {
            var i = 0
            while (i + 4 < len) {
                if (buf[i].toInt() == 0 && buf[i + 1].toInt() == 0) {
                    val nalStart = when {
                        buf[i + 2].toInt() == 1 -> i + 3
                        buf[i + 2].toInt() == 0 && i + 3 < len && buf[i + 3].toInt() == 1 -> i + 4
                        else -> -1
                    }
                    if (nalStart in 0 until len) {
                        val b = buf[nalStart].toInt() and 0xFF
                        if (isHevc) {
                            val nalType = (b shr 1) and 0x3F
                            if (nalType == 32 || nalType == 33 || nalType == 34 || nalType == 19 || nalType == 20) return true
                        } else {
                            val nalType = b and 0x1F
                            if (nalType == 7 || nalType == 8 || nalType == 5) return true
                        }
                        i = nalStart
                        continue
                    }
                }
                i++
            }
            return false
        }

        private fun sleepQuiet(ms: Long) {
            try { Thread.sleep(ms) } catch (_: InterruptedException) {}
        }
    }

    /**
     * Native low-latency Live Audio Player for Blue Iris `GET /audio/{cam}`.
     * Parses standard RIFF/WAVE header (16-bit PCM, G.711 u-law, or G.711 A-law) and plays via AudioTrack.
     */
    private class LiveAudioPlayer {
        private val running = AtomicBoolean(false)
        @Volatile private var worker: Thread? = null
        @Volatile private var activeConn: HttpURLConnection? = null
        @Volatile private var activeTrack: AudioTrack? = null

        fun start(urlStr: String, userAgent: String) {
            stop()
            if (urlStr.isEmpty()) return
            running.set(true)
            val t = Thread {
                runAudioLoop(urlStr, userAgent)
            }.apply {
                name = "BI-AudioListen"
                isDaemon = true
            }
            worker = t
            t.start()
        }

        fun stop() {
            running.set(false)
            try { activeConn?.disconnect() } catch (_: Throwable) {}
            activeConn = null
            try { activeTrack?.pause() } catch (_: Throwable) {}
            try { activeTrack?.flush() } catch (_: Throwable) {}
            try { activeTrack?.release() } catch (_: Throwable) {}
            activeTrack = null
            worker?.interrupt()
            worker = null
        }

        private fun runAudioLoop(urlStr: String, userAgent: String) {
            var conn: HttpURLConnection? = null
            var track: AudioTrack? = null
            try {
                val url = URL(urlStr)
                conn = (url.openConnection() as HttpURLConnection).apply {
                    if (this is HttpsURLConnection) {
                        sslSocketFactory = trustAllSslSocketFactory
                        hostnameVerifier = HostnameVerifier { _, _ -> true }
                    }
                    instanceFollowRedirects = false
                    connectTimeout = 5000
                    readTimeout = 10000
                    setRequestProperty("User-Agent", userAgent)
                    setRequestProperty("Accept", "*/*")
                    setRequestProperty("Connection", "close")
                    connect()
                }
                activeConn = conn
                if (conn.responseCode !in 200..299) return

                val input = BufferedInputStream(conn.inputStream, 16384)
                var audioFormat = 1 // 1=PCM, 6=A-law, 7=u-law
                var channels = 1
                var sampleRate = 8000
                var bitsPerSample = 16

                // Read RIFF/WAVE header if present
                input.mark(64)
                val probe = ByteArray(12)
                var read = 0
                while (read < 12) {
                    val n = input.read(probe, read, 12 - read)
                    if (n <= 0) return
                    read += n
                }

                if (probe[0] == 'R'.code.toByte() && probe[1] == 'I'.code.toByte() &&
                    probe[2] == 'F'.code.toByte() && probe[3] == 'F'.code.toByte()
                ) {
                    // Walk chunks until 'data'
                    val chunkHdr = ByteArray(8)
                    while (running.get()) {
                        var cr = 0
                        while (cr < 8) {
                            val n = input.read(chunkHdr, cr, 8 - cr)
                            if (n <= 0) return
                            cr += n
                        }
                        val chunkId = String(chunkHdr, 0, 4, Charsets.US_ASCII)
                        val chunkSize = (chunkHdr[4].toInt() and 0xFF) or
                            ((chunkHdr[5].toInt() and 0xFF) shl 8) or
                            ((chunkHdr[6].toInt() and 0xFF) shl 16) or
                            ((chunkHdr[7].toInt() and 0xFF) shl 24)

                        if (chunkId == "fmt ") {
                            val fmtSize = chunkSize.coerceIn(16, 256)
                            val fmt = ByteArray(fmtSize)
                            var fr = 0
                            while (fr < fmtSize) {
                                val n = input.read(fmt, fr, fmtSize - fr)
                                if (n <= 0) return
                                fr += n
                            }
                            audioFormat = (fmt[0].toInt() and 0xFF) or ((fmt[1].toInt() and 0xFF) shl 8)
                            channels = ((fmt[2].toInt() and 0xFF) or ((fmt[3].toInt() and 0xFF) shl 8)).coerceIn(1, 2)
                            sampleRate = ((fmt[4].toInt() and 0xFF) or
                                ((fmt[5].toInt() and 0xFF) shl 8) or
                                ((fmt[6].toInt() and 0xFF) shl 16) or
                                ((fmt[7].toInt() and 0xFF) shl 24)).coerceIn(8000, 48000)
                            bitsPerSample = ((fmt[14].toInt() and 0xFF) or ((fmt[15].toInt() and 0xFF) shl 8)).coerceIn(8, 16)
                            val extra = chunkSize - fmtSize
                            if (extra > 0) input.skip(extra.toLong())
                        } else if (chunkId == "data") {
                            break
                        } else {
                            if (chunkSize > 0) input.skip(chunkSize.toLong())
                        }
                    }
                } else {
                    input.reset()
                }

                val channelMask = if (channels == 2) AudioFormat.CHANNEL_OUT_STEREO else AudioFormat.CHANNEL_OUT_MONO
                val minBuf = AudioTrack.getMinBufferSize(sampleRate, channelMask, AudioFormat.ENCODING_PCM_16BIT)
                    .coerceAtLeast(2048)

                track = AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build()
                    )
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(sampleRate)
                            .setChannelMask(channelMask)
                            .build()
                    )
                    .setBufferSizeInBytes(minBuf * 2)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
                activeTrack = track
                track.play()

                val rx = ByteArray(2048)
                val pcmOut = ShortArray(2048)

                while (running.get()) {
                    val n = input.read(rx)
                    if (n <= 0) break
                    if (audioFormat == 7) {
                        for (i in 0 until n) pcmOut[i] = ulawToPcm16(rx[i])
                        track.write(pcmOut, 0, n)
                    } else if (audioFormat == 6) {
                        for (i in 0 until n) pcmOut[i] = alawToPcm16(rx[i])
                        track.write(pcmOut, 0, n)
                    } else if (bitsPerSample == 8) {
                        for (i in 0 until n) pcmOut[i] = (((rx[i].toInt() and 0xFF) - 128) shl 8).toShort()
                        track.write(pcmOut, 0, n)
                    } else {
                        track.write(rx, 0, n)
                    }
                }
            } catch (_: Throwable) {
            } finally {
                try { track?.pause() } catch (_: Throwable) {}
                try { track?.release() } catch (_: Throwable) {}
                try { conn?.disconnect() } catch (_: Throwable) {}
                if (activeTrack == track) activeTrack = null
                if (activeConn == conn) activeConn = null
            }
        }

        private fun ulawToPcm16(uVal: Byte): Short {
            val inv = uVal.toInt().inv() and 0xFF
            val sign = inv and 0x80
            val exponent = (inv shr 4) and 0x07
            val mantissa = inv and 0x0F
            var sample = ((mantissa shl 3) + 0x84) shl exponent
            sample -= 0x84
            return (if (sign != 0) -sample else sample).toShort()
        }

        private fun alawToPcm16(aVal: Byte): Short {
            val v = (aVal.toInt() xor 0x55) and 0xFF
            var t = (v and 0x0F) shl 4
            val seg = (v and 0x70) shr 4
            t = when (seg) {
                0 -> t + 8
                1 -> t + 0x108
                else -> (t + 0x108) shl (seg - 1)
            }
            return (if ((v and 0x80) != 0) t else -t).toShort()
        }
    }

    /**
     * Native Two-Way Push-to-Talk Microphone Streamer for Blue Iris `POST /audio/{cam}`.
     * Captures 8kHz 16-bit mono PCM using hardware voice echo cancellation (`VOICE_COMMUNICATION`).
     */
    private class PushToTalkStreamer {
        private val running = AtomicBoolean(false)
        @Volatile private var worker: Thread? = null
        @Volatile private var activeConn: HttpURLConnection? = null
        @Volatile private var activeRecorder: AudioRecord? = null

        @android.annotation.SuppressLint("MissingPermission")
        fun start(urlStr: String, userAgent: String): Boolean {
            stop()
            if (urlStr.isEmpty()) return false
            val sampleRate = 8000
            val minBuf = AudioRecord.getMinBufferSize(
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            ).coerceAtLeast(1600)

            val recorder = try {
                AudioRecord(
                    MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                    sampleRate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    minBuf * 2
                )
            } catch (_: Throwable) {
                return false
            }

            if (recorder.state != AudioRecord.STATE_INITIALIZED) {
                try { recorder.release() } catch (_: Throwable) {}
                return false
            }

            activeRecorder = recorder
            running.set(true)
            val t = Thread {
                runTalkLoop(urlStr, userAgent, recorder, sampleRate)
            }.apply {
                name = "BI-PushToTalk"
                isDaemon = true
            }
            worker = t
            t.start()
            return true
        }

        fun stop() {
            running.set(false)
            try { activeRecorder?.stop() } catch (_: Throwable) {}
            try { activeRecorder?.release() } catch (_: Throwable) {}
            activeRecorder = null
            try { activeConn?.disconnect() } catch (_: Throwable) {}
            activeConn = null
            worker?.interrupt()
            worker = null
        }

        private fun runTalkLoop(urlStr: String, userAgent: String, recorder: AudioRecord, sampleRate: Int) {
            var conn: HttpURLConnection? = null
            try {
                val url = URL(urlStr)
                conn = (url.openConnection() as HttpURLConnection).apply {
                    if (this is HttpsURLConnection) {
                        sslSocketFactory = trustAllSslSocketFactory
                        hostnameVerifier = HostnameVerifier { _, _ -> true }
                    }
                    requestMethod = "POST"
                    doOutput = true
                    setChunkedStreamingMode(640)
                    connectTimeout = 5000
                    readTimeout = 10000
                    setRequestProperty("User-Agent", userAgent)
                    setRequestProperty("Content-Type", "audio/x-wav")
                    setRequestProperty("Connection", "close")
                }
                activeConn = conn

                val out = conn.outputStream
                out.write(buildStreamingWavHeader(sampleRate, 1, 16))
                out.flush()

                recorder.startRecording()
                val buf = ByteArray(640) // 40ms chunks at 8kHz 16-bit mono
                while (running.get()) {
                    val n = recorder.read(buf, 0, buf.size)
                    if (n > 0) {
                        out.write(buf, 0, n)
                        out.flush()
                    } else if (n < 0) {
                        break
                    }
                }
                try { out.close() } catch (_: Throwable) {}
                try { conn.responseCode } catch (_: Throwable) {}
            } catch (_: Throwable) {
            } finally {
                try { recorder.stop() } catch (_: Throwable) {}
                try { recorder.release() } catch (_: Throwable) {}
                try { conn?.disconnect() } catch (_: Throwable) {}
                if (activeRecorder == recorder) activeRecorder = null
                if (activeConn == conn) activeConn = null
            }
        }

        private fun buildStreamingWavHeader(sampleRate: Int, channels: Int, bitsPerSample: Int): ByteArray {
            val byteRate = sampleRate * channels * bitsPerSample / 8
            val blockAlign = channels * bitsPerSample / 8
            val h = ByteArray(44)
            // RIFF header with indeterminate streaming size (0x7FFFFFFF)
            h[0] = 'R'.code.toByte(); h[1] = 'I'.code.toByte(); h[2] = 'F'.code.toByte(); h[3] = 'F'.code.toByte()
            putIntLE(h, 4, 0x7FFFFFFF)
            h[8] = 'W'.code.toByte(); h[9] = 'A'.code.toByte(); h[10] = 'V'.code.toByte(); h[11] = 'E'.code.toByte()
            // fmt chunk
            h[12] = 'f'.code.toByte(); h[13] = 'm'.code.toByte(); h[14] = 't'.code.toByte(); h[15] = ' '.code.toByte()
            putIntLE(h, 16, 16)
            putShortLE(h, 20, 1) // PCM
            putShortLE(h, 22, channels)
            putIntLE(h, 24, sampleRate)
            putIntLE(h, 28, byteRate)
            putShortLE(h, 32, blockAlign)
            putShortLE(h, 34, bitsPerSample)
            // data chunk
            h[36] = 'd'.code.toByte(); h[37] = 'a'.code.toByte(); h[38] = 't'.code.toByte(); h[39] = 'a'.code.toByte()
            putIntLE(h, 40, 0x7FFFFFD8)
            return h
        }

        private fun putIntLE(b: ByteArray, off: Int, v: Int) {
            b[off] = (v and 0xFF).toByte()
            b[off + 1] = ((v shr 8) and 0xFF).toByte()
            b[off + 2] = ((v shr 16) and 0xFF).toByte()
            b[off + 3] = ((v shr 24) and 0xFF).toByte()
        }

        private fun putShortLE(b: ByteArray, off: Int, v: Int) {
            b[off] = (v and 0xFF).toByte()
            b[off + 1] = ((v shr 8) and 0xFF).toByte()
        }
    }

    companion object {
        private val trustAllSslSocketFactory by lazy {
            val tm = arrayOf<TrustManager>(object : X509TrustManager {
                override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {}
                override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {}
                override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
            })
            val ctx = SSLContext.getInstance("TLS")
            ctx.init(null, tm, SecureRandom())
            ctx.socketFactory
        }
    }
}

