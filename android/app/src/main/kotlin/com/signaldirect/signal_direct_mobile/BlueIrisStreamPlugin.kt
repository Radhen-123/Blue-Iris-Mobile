package com.signaldirect.signal_direct_mobile

import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.Rect
import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Surface
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.BufferedInputStream
import java.io.EOFException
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
    private val textureRegistry: TextureRegistry,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    private val methodChannel = MethodChannel(messenger, "signal_direct/video_stream")
    private val eventChannel = EventChannel(messenger, "signal_direct/video_events")
    private val mainHandler = Handler(Looper.getMainLooper())
    private val nextId = AtomicInteger(1)
    private val streams = ConcurrentHashMap<Int, NativeHardwareStream>()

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
                producer.setSize(width.coerceIn(160, 3840), height.coerceIn(120, 2160))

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
            else -> result.notImplemented()
        }
    }

    fun disposeAll() {
        val all = streams.values.toList()
        streams.clear()
        for (s in all) s.dispose()
    }

    private fun emitEvent(map: Map<String, Any>) {
        mainHandler.post {
            eventSink?.success(map)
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

                // Only show "Connecting..." before the first frame has ever rendered;
                // seamless quality upgrades (Grid <-> Solo) keep the live GPU frame visible!
                if (!everRenderedFrame) {
                    emitEvent(mapOf("streamId" to streamId, "type" to "status", "status" to "Connecting…"))
                }
                val (gotFrame, useCompositor) = streamBinaryVideoOnce(url)
                if (gotFrame) everRenderedFrame = true

                if (disposed.get()) break
                if (restartRequested.get()) {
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

                val input = BufferedInputStream(conn.inputStream, 65536)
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
                val hdrLen = startHdr[5].toInt() and 0xFF
                if (hdrLen > 0) {
                    val infoHdr = ByteArray(hdrLen)
                    readExact(input, infoHdr, hdrLen)
                    if (hdrLen >= 20) {
                        val fourcc = String(infoHdr, 16, 4, Charsets.US_ASCII).uppercase()
                        if (fourcc == "HEVC" || fourcc == "H265" || fourcc == "HVC1") {
                            mime = MediaFormat.MIMETYPE_VIDEO_HEVC
                        } else if (fourcc == "JPEG" || fourcc == "MJPG") {
                            return Pair(false, true)
                        }
                    }
                }

                val blockHdr = ByteArray(5)
                val videoHdr = ByteArray(18)
                val audioHdr = ByteArray(4)
                val statusLen = ByteArray(1)
                val statusPayload = ByteArray(256)
                var packetBuf = ByteArray(256 * 1024)
                val bufferInfo = MediaCodec.BufferInfo()
                val openedAt = System.currentTimeMillis()
                var lastTelemetry = -1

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
                            val rawSize = readIntBE(videoHdr, 14)
                            if (rawSize <= 0 || rawSize > 16_000_000) break
                            if (packetBuf.size < rawSize) {
                                packetBuf = ByteArray(maxOf(rawSize, packetBuf.size * 2))
                            }
                            readExact(input, packetBuf, rawSize)

                            // Lazy-create MediaCodec ONLY when real video NALs arrive (keeps Surface untouched for virtual status pages!)
                            // Use safe <=1280x720 initial format so 180-deg 4K panoramic cameras never fail configure() on emulators/phones.
                            if (codec == null) {
                                try {
                                    val c = MediaCodec.createDecoderByType(mime)
                                    val safeW = initialWidth.coerceIn(320, 1280)
                                    val safeH = initialHeight.coerceIn(180, 720)
                                    val fmt = MediaFormat.createVideoFormat(mime, safeW, safeH)
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                                        fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                                    }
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
                            val inIdx = activeCodec.dequeueInputBuffer(10_000)
                            if (inIdx >= 0) {
                                val inBuf: ByteBuffer? = activeCodec.getInputBuffer(inIdx)
                                inBuf?.clear()
                                inBuf?.put(packetBuf, 0, rawSize)
                                val ptsUs = System.nanoTime() / 1000L
                                activeCodec.queueInputBuffer(inIdx, 0, rawSize, ptsUs, 0)
                            }

                            var outIdx = activeCodec.dequeueOutputBuffer(bufferInfo, 0)
                            while (outIdx >= 0 || outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                                if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                                    val outFmt = activeCodec.outputFormat
                                    val w = outFmt.getInteger(MediaFormat.KEY_WIDTH)
                                    val h = outFmt.getInteger(MediaFormat.KEY_HEIGHT)
                                    if (w >= 64 && h >= 64) {
                                        producer.setSize(w, h)
                                        emitEvent(mapOf("streamId" to streamId, "type" to "frameSize", "width" to w, "height" to h))
                                    }
                                } else if (outIdx >= 0) {
                                    // Zero-copy GPU Surface render!
                                    activeCodec.releaseOutputBuffer(outIdx, true)
                                    if (!gotFrame) {
                                        gotFrame = true
                                        conn.readTimeout = 15000
                                        emitEvent(mapOf("streamId" to streamId, "type" to "status", "status" to "Live"))
                                    }
                                }
                                outIdx = activeCodec.dequeueOutputBuffer(bufferInfo, 0)
                            }
                        }
                        1 -> { // Audio block (skip in Phase 1)
                            readExact(input, audioHdr, 4)
                            val audioBytes = readIntBE(audioHdr, 0)
                            if (audioBytes < 0 || audioBytes > 2_000_000) break
                            if (audioBytes > 0) skipExact(input, audioBytes)
                        }
                        2 -> { // Status & Telemetry flags
                            readExact(input, statusLen, 1)
                            val rem = (statusLen[0].toInt() and 0xFF) - 6
                            if (rem < 0) break
                            if (rem > 0) {
                                readExact(input, statusPayload, rem.coerceAtMost(statusPayload.size))
                                if (rem >= 2) {
                                    val flags = statusPayload[1].toInt() and 0xFF
                                    val isRec = (flags and 0x02) != 0
                                    val isMotion = (flags and 0x04) != 0
                                    val isTrig = (flags and 0x08) != 0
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

        private fun sleepQuiet(ms: Long) {
            try { Thread.sleep(ms) } catch (_: InterruptedException) {}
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

