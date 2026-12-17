import Foundation
import Flutter
import AVFoundation
import AudioToolbox
import VideoToolbox
import CoreMedia
import CoreVideo
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
    private var streamPlugin: BlueIrisStreamPlugin?

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        GeneratedPluginRegistrant.register(with: self)

        if let controller = window?.rootViewController as? FlutterViewController {
            streamPlugin = BlueIrisStreamPlugin(
                textureRegistry: controller.engine.textureRegistry,
                messenger: controller.binaryMessenger
            )
        }

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    override func applicationWillTerminate(_ application: UIApplication) {
        streamPlugin?.disposeAll()
        super.applicationWillTerminate(application)
    }
}

/// Zero-copy iOS Hardware Video Decoder Plugin for Blue Iris `/video/{cam}/2.0`.
/// Feeds raw Annex-B H.264/HEVC NAL units into Apple VideoToolbox (`VTDecompressionSession`)
/// outputting IOSurface-backed `CVPixelBuffer` directly to Impeller Metal via `FlutterTexture`.
final class BlueIrisStreamPlugin: NSObject, FlutterStreamHandler {
    private let textureRegistry: FlutterTextureRegistry
    private let methodChannel: FlutterMethodChannel
    private let eventChannel: FlutterEventChannel

    private let lock = NSLock()
    private var nextStreamId: Int = 1
    private var streams: [Int: NativeVideoToolboxStream] = [:]
    private let audioPlayer = NativeAudioListenPlayer()
    private let talkbackStreamer = NativePushToTalkStreamer()
    private var eventSink: FlutterEventSink?

    init(textureRegistry: FlutterTextureRegistry, messenger: FlutterBinaryMessenger) {
        self.textureRegistry = textureRegistry
        self.methodChannel = FlutterMethodChannel(name: "signal_direct/video_stream", binaryMessenger: messenger)
        self.eventChannel = FlutterEventChannel(name: "signal_direct/video_events", binaryMessenger: messenger)
        super.init()

        self.methodChannel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
        self.eventChannel.setStreamHandler(self)
    }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }

    private func emitEvent(_ payload: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.eventSink?(payload)
        }
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "getMaxHardwareDecoders":
            result(12)
        case "createStream":
            let url = args?["url"] as? String ?? ""
            let fallbackUrl = args?["fallbackImageUrl"] as? String ?? ""
            let userAgent = args?["userAgent"] as? String ?? "Mozilla/5.0"

            lock.lock()
            let streamId = nextStreamId
            nextStreamId += 1
            lock.unlock()

            let stream = NativeVideoToolboxStream(
                streamId: streamId,
                textureRegistry: textureRegistry,
                url: url,
                fallbackUrl: fallbackUrl,
                userAgent: userAgent,
                emitEvent: { [weak self] ev in self?.emitEvent(ev) }
            )
            let textureId = textureRegistry.register(stream)
            stream.textureId = textureId

            lock.lock()
            streams[streamId] = stream
            lock.unlock()

            stream.start()
            result(["streamId": streamId, "textureId": textureId])

        case "updateStream":
            let streamId = args?["streamId"] as? Int ?? -1
            let url = args?["url"] as? String ?? ""
            let fallbackUrl = args?["fallbackImageUrl"] as? String ?? ""
            lock.lock()
            let stream = streams[streamId]
            lock.unlock()
            stream?.updateUrls(url: url, fallbackUrl: fallbackUrl)
            result(nil)

        case "disposeStream":
            let streamId = args?["streamId"] as? Int ?? -1
            lock.lock()
            let stream = streams.removeValue(forKey: streamId)
            lock.unlock()
            stream?.dispose()
            result(nil)

        case "disposeAllStreams":
            disposeAll()
            result(nil)

        case "startAudioListen":
            let url = args?["url"] as? String ?? ""
            let userAgent = args?["userAgent"] as? String ?? "Mozilla/5.0"
            audioPlayer.start(urlString: url, userAgent: userAgent)
            result(true)

        case "stopAudioListen":
            audioPlayer.stop()
            result(nil)

        case "startTalkback":
            let url = args?["url"] as? String ?? ""
            let userAgent = args?["userAgent"] as? String ?? "Mozilla/5.0"
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    if !granted {
                        result("denied")
                    } else {
                        let ok = self?.talkbackStreamer.start(urlString: url, userAgent: userAgent) ?? false
                        result(ok ? "ok" : "error")
                    }
                }
            }

        case "stopTalkback":
            talkbackStreamer.stop()
            result(nil)

        case "saveImageToGallery":
            if let typed = args?["bytes"] as? FlutterStandardTypedData,
               let image = UIImage(data: typed.data) {
                UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                result(true)
            } else {
                result(false)
            }

        case "saveVideoToGallery":
            if let filePath = args?["filePath"] as? String,
               UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(filePath) {
                UISaveVideoAtPathToSavedPhotosAlbum(filePath, nil, nil, nil)
                result(true)
            } else {
                result(false)
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    func disposeAll() {
        audioPlayer.stop()
        talkbackStreamer.stop()
        lock.lock()
        let all = Array(streams.values)
        streams.removeAll()
        lock.unlock()
        for s in all { s.dispose() }
    }
}

private final class NativeVideoToolboxStream: NSObject, FlutterTexture, URLSessionDataDelegate {
    private enum ParserState {
        case waitingStartHeader
        case waitingInfoHeader(Int)
        case waitingBlockHeader
        case waitingVideoHeader
        case waitingVideoPayload(Int)
        case waitingAudioHeader
        case waitingAudioPayload(Int)
        case waitingStatusLen
        case waitingStatusPayload(Int)
    }

    let streamId: Int
    var textureId: Int64 = -1

    private let textureRegistry: FlutterTextureRegistry
    private let userAgent: String
    private let emitEvent: ([String: Any]) -> Void

    private let workQueue: DispatchQueue
    private let pixelLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?

    private var urlSession: URLSession?
    private var dataTask: URLSessionDataTask?
    private var currentUrl: String
    private var currentFallbackUrl: String
    private var disposed = false

    private var rxBuffer = Data()
    private var state: ParserState = .waitingStartHeader
    private var isHevc = false
    private var gotFrame = false
    private var everRenderedFrame = false
    private var streamOpenedAt = Date()
    private var lastReportedW = 0
    private var lastReportedH = 0
    private var lastTelemetry = -1
    private var lastVideoFrameUtcMs: Int64 = 0
    private var anchorFrameUtcMs: Int64 = 0
    private var anchorWallMs: Double = 0
    private var lastReportedUtcWallMs: Double = 0
    private var streamAudioSampleRate: Double = 8000
    private var streamAudioChannels: UInt32 = 1
    private var streamAudioEngine: AVAudioEngine?
    private var streamAudioNode: AVAudioPlayerNode?
    private var streamAudioFormat: AVAudioFormat?
    private var aacDecoder: NativeAdtsAacDecoder?

    private var formatDesc: CMVideoFormatDescription?
    private var vtSession: VTDecompressionSession?
    private var cachedVps: Data?
    private var cachedSps: Data?
    private var cachedPps: Data?

    init(
        streamId: Int,
        textureRegistry: FlutterTextureRegistry,
        url: String,
        fallbackUrl: String,
        userAgent: String,
        emitEvent: @escaping ([String: Any]) -> Void
    ) {
        self.streamId = streamId
        self.textureRegistry = textureRegistry
        self.currentUrl = url
        self.currentFallbackUrl = fallbackUrl
        self.userAgent = userAgent
        self.emitEvent = emitEvent
        self.workQueue = DispatchQueue(label: "com.signaldirect.vt.\(streamId)", qos: .userInteractive)
        super.init()
    }

    func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        pixelLock.lock()
        defer { pixelLock.unlock() }
        guard let pb = latestPixelBuffer else { return nil }
        return Unmanaged.passRetained(pb)
    }

    func start() {
        workQueue.async { [weak self] in
            self?.openStream()
        }
    }

    func updateUrls(url: String, fallbackUrl: String) {
        workQueue.async { [weak self] in
            guard let self = self, !self.disposed else { return }
            if self.currentUrl == url && self.currentFallbackUrl == fallbackUrl { return }
            self.currentUrl = url
            self.currentFallbackUrl = fallbackUrl
            self.closeConnectionOnly()
            self.openStream()
        }
    }

    func dispose() {
        workQueue.async { [weak self] in
            guard let self = self, !self.disposed else { return }
            self.disposed = true
            self.closeConnectionOnly()
            self.teardownDecoder()
            self.pixelLock.lock()
            self.latestPixelBuffer = nil
            self.pixelLock.unlock()
            if self.textureId >= 0 {
                let tid = self.textureId
                self.textureId = -1
                DispatchQueue.main.async {
                    self.textureRegistry.unregisterTexture(tid)
                }
            }
        }
    }

    private func closeConnectionOnly() {
        dataTask?.cancel()
        dataTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
    }

    private func teardownDecoder() {
        streamAudioNode?.stop()
        streamAudioEngine?.stop()
        streamAudioNode = nil
        streamAudioEngine = nil
        streamAudioFormat = nil
        aacDecoder?.dispose()
        aacDecoder = nil
        if let s = vtSession {
            VTDecompressionSessionInvalidate(s)
            vtSession = nil
        }
        formatDesc = nil
        cachedVps = nil
        cachedSps = nil
        cachedPps = nil
    }

    private func openStream() {
        guard !disposed, let url = URL(string: currentUrl) else { return }
        closeConnectionOnly()
        teardownDecoder()

        rxBuffer.removeAll(keepingCapacity: true)
        state = .waitingStartHeader
        isHevc = false
        gotFrame = false
        streamOpenedAt = Date()
        lastTelemetry = -1
        lastVideoFrameUtcMs = 0
        anchorFrameUtcMs = 0
        anchorWallMs = 0
        lastReportedUtcWallMs = 0

        let isTimeline = currentUrl.contains("/time/")
        if !everRenderedFrame || isTimeline {
            emitEvent(["streamId": streamId, "type": "status", "status": isTimeline ? "Seeking…" : "Connecting…"])
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 0
        cfg.httpAdditionalHeaders = [
            "User-Agent": userAgent,
            "Accept": "*/*",
            "Connection": "close"
        ]
        let opQueue = OperationQueue()
        opQueue.underlyingQueue = workQueue
        opQueue.maxConcurrentOperationCount = 1

        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)
        self.urlSession = session

        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let task = session.dataTask(with: req)
        self.dataTask = task
        task.resume()

        // Fast fallback for virtual status cameras (e.g. X-401) that never emit H.264 packets
        let expectedOpenTime = streamOpenedAt
        workQueue.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self = self, !self.disposed, !self.gotFrame, self.streamOpenedAt == expectedOpenTime else { return }
            self.startCompositorFallback()
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        emitEvent(["streamId": streamId, "type": "authExpired"])
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, (http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 302) {
            emitEvent(["streamId": streamId, "type": "authExpired"])
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !disposed else { return }
        rxBuffer.append(data)
        processRxBuffer()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !disposed, task == self.dataTask else { return }
        if currentUrl.contains("/time/") {
            emitEvent(["streamId": streamId, "type": "eof"])
            return
        }
        workQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.openStream()
        }
    }

    private func processRxBuffer() {
        while !disposed {
            switch state {
            case .waitingStartHeader:
                guard rxBuffer.count >= 6 else { return }
                let hdr = rxBuffer.prefix(6)
                rxBuffer.removeFirst(6)
                if hdr[hdr.startIndex] == UInt8(ascii: "<") {
                    emitEvent(["streamId": streamId, "type": "authExpired"])
                    closeConnectionOnly()
                    return
                }
                let magic = String(bytes: hdr.prefix(4), encoding: .ascii)
                guard magic == "blue" else {
                    closeConnectionOnly()
                    return
                }
                let infoLen = Int(hdr[hdr.index(hdr.startIndex, offsetBy: 5)])
                state = infoLen > 0 ? .waitingInfoHeader(infoLen) : .waitingBlockHeader

            case .waitingInfoHeader(let len):
                guard rxBuffer.count >= len else { return }
                let info = rxBuffer.prefix(len)
                rxBuffer.removeFirst(len)
                if len >= 14 {
                    let sr = readUInt32BE(info, offset: 8)
                    if sr >= 8000 && sr <= 48000 { streamAudioSampleRate = Double(sr) }
                    let ch = info[info.index(info.startIndex, offsetBy: 12)]
                    if ch == 1 || ch == 2 { streamAudioChannels = UInt32(ch) }
                }
                if len >= 20 {
                    let s = info.index(info.startIndex, offsetBy: 16)
                    let e = info.index(s, offsetBy: 4)
                    let fourcc = (String(bytes: info[s..<e], encoding: .ascii) ?? "").uppercased()
                    isHevc = (fourcc == "HEVC" || fourcc == "H265" || fourcc == "HVC1")
                    if fourcc == "JPEG" || fourcc == "MJPG" {
                        startCompositorFallback()
                        return
                    }
                }
                state = .waitingBlockHeader

            case .waitingBlockHeader:
                guard rxBuffer.count >= 5 else { return }
                let hdr = rxBuffer.prefix(5)
                rxBuffer.removeFirst(5)
                let magic = String(bytes: hdr.prefix(4), encoding: .ascii)
                guard magic == "Blue" else {
                    closeConnectionOnly()
                    return
                }
                let blockType = hdr[hdr.index(hdr.startIndex, offsetBy: 4)]
                switch blockType {
                case 0: state = .waitingVideoHeader
                case 1: state = .waitingAudioHeader
                case 2: state = .waitingStatusLen
                default:
                    closeConnectionOnly()
                    return
                }

            case .waitingVideoHeader:
                guard rxBuffer.count >= 18 else { return }
                let hdr = rxBuffer.prefix(18)
                rxBuffer.removeFirst(18)
                lastVideoFrameUtcMs = readInt64LE(hdr, offset: 6)
                let size = readUInt32BE(hdr, offset: 14)
                guard size > 0 && size <= 16_000_000 else {
                    closeConnectionOnly()
                    return
                }
                state = .waitingVideoPayload(Int(size))

            case .waitingVideoPayload(let size):
                guard rxBuffer.count >= size else { return }
                let payload = Data(rxBuffer.prefix(size))
                rxBuffer.removeFirst(size)
                if currentUrl.contains("/time/"),
                   lastVideoFrameUtcMs > 946_684_800_000,
                   lastVideoFrameUtcMs < 4_102_444_800_000 {
                    let speedScale = parseSpeedScale(currentUrl)
                    let nowMs = Date().timeIntervalSince1970 * 1000.0
                    if anchorFrameUtcMs == 0 || abs(lastVideoFrameUtcMs - anchorFrameUtcMs) > 4000 {
                        anchorFrameUtcMs = lastVideoFrameUtcMs
                        anchorWallMs = nowMs
                    } else {
                        let expectedWallMs = anchorWallMs + Double(lastVideoFrameUtcMs - anchorFrameUtcMs) / speedScale
                        let waitMs = expectedWallMs - nowMs
                        if waitMs >= 2.0 && waitMs <= 320.0 {
                            Thread.sleep(forTimeInterval: waitMs / 1000.0)
                        } else if waitMs > 320.0 || waitMs < -600.0 {
                            anchorFrameUtcMs = lastVideoFrameUtcMs
                            anchorWallMs = Date().timeIntervalSince1970 * 1000.0
                        }
                    }
                    let reportNow = Date().timeIntervalSince1970 * 1000.0
                    if reportNow - lastReportedUtcWallMs >= 200.0 {
                        lastReportedUtcWallMs = reportNow
                        emitEvent(["streamId": streamId, "type": "frameUtc", "utcMs": lastVideoFrameUtcMs])
                    }
                }
                decodeAnnexBPacket(payload)
                state = .waitingBlockHeader

            case .waitingAudioHeader:
                guard rxBuffer.count >= 4 else { return }
                let hdr = rxBuffer.prefix(4)
                rxBuffer.removeFirst(4)
                let size = Int(readUInt32BE(hdr, offset: 0))
                guard size >= 0 && size <= 2_000_000 else {
                    closeConnectionOnly()
                    return
                }
                state = size > 0 ? .waitingAudioPayload(size) : .waitingBlockHeader

            case .waitingAudioPayload(let size):
                guard rxBuffer.count >= size else { return }
                let payload = Data(rxBuffer.prefix(size))
                rxBuffer.removeFirst(size)
                if currentUrl.contains("audio=1") {
                    playEmbeddedAudioPacket(payload)
                }
                state = .waitingBlockHeader

            case .waitingStatusLen:
                guard rxBuffer.count >= 1 else { return }
                let totalLen = Int(rxBuffer.removeFirst())
                let rem = totalLen - 6
                guard rem >= 0 else {
                    closeConnectionOnly()
                    return
                }
                state = rem > 0 ? .waitingStatusPayload(rem) : .waitingBlockHeader

            case .waitingStatusPayload(let rem):
                guard rxBuffer.count >= rem else { return }
                let payload = rxBuffer.prefix(rem)
                rxBuffer.removeFirst(rem)
                if rem >= 5 {
                    let isRec = payload[payload.startIndex] != 0
                    let isMotion = payload[payload.index(payload.startIndex, offsetBy: 1)] != 0
                    let isTrig = payload[payload.index(payload.startIndex, offsetBy: 3)] != 0
                    let packed = (isRec ? 1 : 0) | (isMotion ? 2 : 0) | (isTrig ? 4 : 0)
                    if packed != lastTelemetry {
                        lastTelemetry = packed
                        emitEvent([
                            "streamId": streamId,
                            "type": "telemetry",
                            "rec": isRec,
                            "motion": isMotion,
                            "triggered": isTrig
                        ])
                    }
                }
                if !gotFrame && Date().timeIntervalSince(streamOpenedAt) > 3.5 {
                    startCompositorFallback()
                    return
                }
                state = .waitingBlockHeader
            }
        }
    }

    private func decodeAnnexBPacket(_ data: Data) {
        let nals = splitAnnexBNals(data)
        if nals.isEmpty { return }

        var avccPayload = Data()
        var paramsUpdated = false

        for nal in nals {
            guard !nal.isEmpty else { continue }
            if isHevc {
                let nalType = (nal[0] >> 1) & 0x3F
                if nalType == 32 { cachedVps = nal; paramsUpdated = true; continue }
                if nalType == 33 { cachedSps = nal; paramsUpdated = true; continue }
                if nalType == 34 { cachedPps = nal; paramsUpdated = true; continue }
            } else {
                let nalType = nal[0] & 0x1F
                if nalType == 7 { cachedSps = nal; paramsUpdated = true; continue }
                if nalType == 8 { cachedPps = nal; paramsUpdated = true; continue }
            }

            var lenBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lenBE) { avccPayload.append(contentsOf: $0) }
            avccPayload.append(nal)
        }

        if paramsUpdated || vtSession == nil {
            ensureVideoToolboxSession()
        }

        guard let session = vtSession, let desc = formatDesc, !avccPayload.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let count = avccPayload.count
        let status = avccPayload.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            let allocStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: count,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            if allocStatus != kCMBlockBufferNoErr || blockBuffer == nil { return allocStatus }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer!,
                offsetIntoDestination: 0,
                dataLength: count
            )
        }
        guard status == kCMBlockBufferNoErr, let bb = blockBuffer else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = count
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return }

        var flagsOut: VTDecodeInfoFlags = []
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sb,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: &flagsOut
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self = self, status == noErr, let pb = imageBuffer, !self.disposed else { return }
            self.publishPixelBuffer(pb)
        }
    }

    private func ensureVideoToolboxSession() {
        var newDesc: CMVideoFormatDescription?
        if isHevc {
            guard let vps = cachedVps, let sps = cachedSps, let pps = cachedPps else { return }
            vps.withUnsafeBytes { vPtr in
                sps.withUnsafeBytes { sPtr in
                    pps.withUnsafeBytes { pPtr in
                        guard let vb = vPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let sb = sPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let pb = pPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        let ptrs: [UnsafePointer<UInt8>] = [vb, sb, pb]
                        let sizes: [Int] = [vps.count, sps.count, pps.count]
                        CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: ptrs,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &newDesc
                        )
                    }
                }
            }
        } else {
            guard let sps = cachedSps, let pps = cachedPps else { return }
            sps.withUnsafeBytes { sPtr in
                pps.withUnsafeBytes { pPtr in
                    guard let sb = sPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let pb = pPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let ptrs: [UnsafePointer<UInt8>] = [sb, pb]
                    let sizes: [Int] = [sps.count, pps.count]
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &newDesc
                    )
                }
            }
        }

        guard let desc = newDesc else { return }
        if let existing = vtSession {
            VTDecompressionSessionInvalidate(existing)
            vtSession = nil
        }
        formatDesc = desc

        let dstAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var session: VTDecompressionSession?
        let rc = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc,
            decoderSpecification: nil,
            imageBufferAttributes: dstAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        if rc == noErr {
            vtSession = session
        }
    }

    private func publishPixelBuffer(_ pb: CVPixelBuffer) {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)

        pixelLock.lock()
        latestPixelBuffer = pb
        pixelLock.unlock()

        if textureId >= 0 {
            let tid = textureId
            DispatchQueue.main.async { [weak self] in
                self?.textureRegistry.textureFrameAvailable(tid)
            }
        }

        if w != lastReportedW || h != lastReportedH {
            lastReportedW = w
            lastReportedH = h
            emitEvent(["streamId": streamId, "type": "frameSize", "width": w, "height": h])
        }
        if !gotFrame {
            gotFrame = true
            everRenderedFrame = true
            emitEvent(["streamId": streamId, "type": "status", "status": "Live"])
        }
    }

    private func startCompositorFallback() {
        closeConnectionOnly()
        pollCompositorImageOnce()
    }

    private func pollCompositorImageOnce() {
        guard !disposed, let url = URL(string: "\(currentFallbackUrl)&_t=\(Int(Date().timeIntervalSince1970 * 1000))") else { return }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpAdditionalHeaders = ["User-Agent": userAgent]
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session.dataTask(with: url) { [weak self] data, _, _ in
            defer { session.invalidateAndCancel() }
            guard let self = self, !self.disposed else { return }
            if let data = data, let uiImg = UIImage(data: data), let cg = uiImg.cgImage {
                if let pb = self.cgImageToPixelBuffer(cg) {
                    self.publishPixelBuffer(pb)
                }
            }
            self.workQueue.asyncAfter(deadline: .now() + 0.95) { [weak self] in
                self?.pollCompositorImageOnce()
            }
        }.resume()
    }

    private func cgImageToPixelBuffer(_ cgImage: CGImage) -> CVPixelBuffer? {
        let w = cgImage.width
        let h = cgImage.height
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let outPb = pb else { return nil }
        CVPixelBufferLockBaseAddress(outPb, [])
        defer { CVPixelBufferUnlockBaseAddress(outPb, []) }
        if let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(outPb),
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(outPb),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) {
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return outPb
    }

    private func splitAnnexBNals(_ data: Data) -> [Data] {
        var nals: [Data] = []
        let bytes = [UInt8](data)
        let count = bytes.count
        var i = 0
        var nalStart = -1

        while i < count {
            var scLen = 0
            if i + 3 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                scLen = 4
            } else if i + 2 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                scLen = 3
            }

            if scLen > 0 {
                if nalStart >= 0 && i > nalStart {
                    nals.append(Data(bytes[nalStart..<i]))
                }
                i += scLen
                nalStart = i
                continue
            }
            i += 1
        }
        if nalStart >= 0 && count > nalStart {
            nals.append(Data(bytes[nalStart..<count]))
        }
        return nals
    }

    private func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        let i0 = data.index(data.startIndex, offsetBy: offset)
        let b0 = UInt32(data[i0])
        let b1 = UInt32(data[data.index(after: i0)])
        let b2 = UInt32(data[data.index(i0, offsetBy: 2)])
        let b3 = UInt32(data[data.index(i0, offsetBy: 3)])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    private func readInt64LE(_ data: Data, offset: Int) -> Int64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            let idx = data.index(data.startIndex, offsetBy: offset + i)
            v |= UInt64(data[idx]) << UInt64(i * 8)
        }
        return Int64(bitPattern: v)
    }

    private func playEmbeddedAudioPacket(_ payload: Data) {
        guard payload.count >= 4 else { return }
        let bytes = [UInt8](payload)

        // Decode ADTS AAC frames natively via CoreAudio AudioConverter (matches Android AAC parity)
        if bytes[0] == 0xFF && (bytes[1] & 0xF0) == 0xF0 {
            if aacDecoder == nil {
                aacDecoder = NativeAdtsAacDecoder()
            }
            if let decoded = aacDecoder?.decodeAdtsPacket(bytes), !decoded.pcm.isEmpty {
                playPcm16Samples(decoded.pcm, sampleRate: decoded.sampleRate, channels: decoded.channels)
            }
            return
        }

        // Raw 16-bit LE PCM fallback
        playPcm16Samples(bytes, sampleRate: streamAudioSampleRate, channels: streamAudioChannels)
    }

    private func playPcm16Samples(_ bytes: [UInt8], sampleRate: Double, channels: UInt32) {
        let ch = max(1, min(2, Int(channels)))
        let sr = max(8000.0, min(48000.0, sampleRate))

        let formatChanged = streamAudioFormat == nil ||
            abs((streamAudioFormat?.sampleRate ?? 0) - sr) > 1.0 ||
            streamAudioFormat?.channelCount != UInt32(ch)

        if streamAudioEngine == nil || formatChanged {
            streamAudioNode?.stop()
            streamAudioEngine?.stop()
            streamAudioNode = nil
            streamAudioEngine = nil
            streamAudioFormat = nil
            do {
                let av = AVAudioSession.sharedInstance()
                try av.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
                try av.setActive(true)
            } catch {}
            let eng = AVAudioEngine()
            let node = AVAudioPlayerNode()
            guard let fmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sr,
                channels: UInt32(ch),
                interleaved: false
            ) else { return }
            eng.attach(node)
            eng.connect(node, to: eng.mainMixerNode, format: fmt)
            do {
                try eng.start()
                node.play()
                streamAudioEngine = eng
                streamAudioNode = node
                streamAudioFormat = fmt
            } catch {
                return
            }
        }

        guard let node = streamAudioNode, let fmt = streamAudioFormat else { return }
        let frameCount = bytes.count / (2 * ch)
        guard frameCount > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frameCount)),
              let chData = buf.floatChannelData else { return }
        buf.frameLength = AVAudioFrameCount(frameCount)
        for f in 0..<frameCount {
            for c in 0..<ch {
                let idx = (f * ch + c) * 2
                let s = Int16(bitPattern: UInt16(bytes[idx]) | (UInt16(bytes[idx + 1]) << 8))
                chData[c][f] = Float(s) / 32768.0
            }
        }
        node.scheduleBuffer(buf, completionHandler: nil)
    }

    private func parseSpeedScale(_ url: String) -> Double {
        guard let range = url.range(of: "speed=") else { return 1.0 }
        let suffix = url[range.upperBound...]
        let digits = suffix.prefix { $0.isNumber }
        let pct = Double(digits) ?? 100.0
        return max(0.5, min(8.0, pct / 100.0))
    }
}

/// Native low-latency iOS Live Audio Player for Blue Iris `GET /audio/{cam}`.
/// Parses RIFF/WAVE header (16-bit PCM, G.711 u-law, or G.711 A-law) and schedules buffers on AVAudioPlayerNode.
private final class NativeAudioListenPlayer: NSObject, URLSessionDataDelegate {
    private let queue = DispatchQueue(label: "com.signaldirect.audio.listen", qos: .userInteractive)
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var outFormat: AVAudioFormat?

    private var rxBuffer = Data()
    private var headerParsed = false
    private var audioFormatTag: UInt16 = 1
    private var channels: UInt32 = 1
    private var sampleRate: Double = 8000
    private var bitsPerSample: UInt16 = 16
    private var stopped = true

    func start(urlString: String, userAgent: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stopLocked()
            guard let url = URL(string: urlString) else { return }

            self.stopped = false
            self.headerParsed = false
            self.rxBuffer.removeAll(keepingCapacity: true)
            self.audioFormatTag = 1
            self.channels = 1
            self.sampleRate = 8000
            self.bitsPerSample = 16

            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 10
            cfg.timeoutIntervalForResource = 0
            cfg.httpAdditionalHeaders = [
                "User-Agent": userAgent,
                "Accept": "*/*",
                "Connection": "close"
            ]
            let opQ = OperationQueue()
            opQ.underlyingQueue = self.queue
            opQ.maxConcurrentOperationCount = 1

            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: opQ)
            self.session = s
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let t = s.dataTask(with: req)
            self.task = t
            t.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func stopLocked() {
        stopped = true
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
        outFormat = nil
        rxBuffer.removeAll(keepingCapacity: false)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !stopped, dataTask == self.task else { return }
        rxBuffer.append(data)

        if !headerParsed {
            if !tryParseWavHeader() { return }
            setupAudioEngine()
        }

        let bytesPerFrame = max(1, Int(channels) * (audioFormatTag == 1 && bitsPerSample == 16 ? 2 : 1))
        let usable = (rxBuffer.count / bytesPerFrame) * bytesPerFrame
        guard usable >= 160 else { return }

        let chunk = rxBuffer.prefix(usable)
        rxBuffer.removeFirst(usable)
        enqueueSamples(chunk)
    }

    private func tryParseWavHeader() -> Bool {
        if rxBuffer.count < 12 { return false }
        let bytes = [UInt8](rxBuffer)
        // Check RIFF
        if !(bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46) {
            headerParsed = true
            return true
        }
        var off = 12
        while off + 8 <= bytes.count {
            let id = String(bytes: bytes[off..<(off + 4)], encoding: .ascii) ?? ""
            let sz = Int(readUInt32LE(bytes, off + 4))
            off += 8
            if id == "fmt " {
                if off + 16 > bytes.count { return false }
                audioFormatTag = readUInt16LE(bytes, off)
                channels = UInt32(max(1, min(2, Int(readUInt16LE(bytes, off + 2)))))
                sampleRate = Double(max(8000, min(48000, Int(readUInt32LE(bytes, off + 4)))))
                bitsPerSample = readUInt16LE(bytes, off + 14)
                if off + sz > bytes.count { return false }
                off += sz
            } else if id == "data" {
                rxBuffer.removeFirst(off)
                headerParsed = true
                return true
            } else {
                if off + sz > bytes.count { return false }
                off += sz
            }
        }
        return false
    }

    private func setupAudioEngine() {
        do {
            let avSession = AVAudioSession.sharedInstance()
            try avSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
            try avSession.setActive(true)
        } catch {}

        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        ) else { return }

        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        do {
            try eng.start()
            node.play()
            self.engine = eng
            self.playerNode = node
            self.outFormat = fmt
        } catch {}
    }

    private func enqueueSamples(_ chunk: Data) {
        guard let node = playerNode, let fmt = outFormat else { return }
        let ch = Int(channels)
        let is16BitPcm = (audioFormatTag == 1 && bitsPerSample == 16)
        let frameCount = is16BitPcm ? (chunk.count / (2 * ch)) : (chunk.count / ch)
        guard frameCount > 0,
              let pcmBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frameCount)),
              let chData = pcmBuf.floatChannelData else { return }
        pcmBuf.frameLength = AVAudioFrameCount(frameCount)

        chunk.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for f in 0..<frameCount {
                for c in 0..<ch {
                    let sampleIdx = f * ch + c
                    let v: Float
                    if audioFormatTag == 7 {
                        v = Float(ulawToInt16(ptr[sampleIdx])) / 32768.0
                    } else if audioFormatTag == 6 {
                        v = Float(alawToInt16(ptr[sampleIdx])) / 32768.0
                    } else if bitsPerSample == 8 {
                        v = (Float(ptr[sampleIdx]) - 128.0) / 128.0
                    } else {
                        let lo = Int16(ptr[sampleIdx * 2])
                        let hi = Int16(ptr[sampleIdx * 2 + 1])
                        let s = Int16(bitPattern: UInt16(bitPattern: lo) & 0xFF | (UInt16(bitPattern: hi) << 8))
                        v = Float(s) / 32768.0
                    }
                    chData[c][f] = v
                }
            }
        }
        node.scheduleBuffer(pcmBuf, completionHandler: nil)
    }

    private func ulawToInt16(_ uVal: UInt8) -> Int16 {
        let inv = Int(~uVal) & 0xFF
        let sign = inv & 0x80
        let exponent = (inv >> 4) & 0x07
        let mantissa = inv & 0x0F
        var sample = ((mantissa << 3) + 0x84) << exponent
        sample -= 0x84
        return Int16(clamping: sign != 0 ? -sample : sample)
    }

    private func alawToInt16(_ aVal: UInt8) -> Int16 {
        let v = Int(aVal ^ 0x55) & 0xFF
        var t = (v & 0x0F) << 4
        let seg = (v & 0x70) >> 4
        if seg == 0 { t += 8 }
        else if seg == 1 { t += 0x108 }
        else { t = (t + 0x108) << (seg - 1) }
        return Int16(clamping: (v & 0x80) != 0 ? t : -t)
    }

    private func readUInt16LE(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private func readUInt32LE(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
}

/// Native iOS Push-to-Talk Microphone Streamer for Blue Iris `POST /audio/{cam}`.
/// Captures hardware-echo-cancelled mic audio, converts to 8kHz 16-bit mono PCM, and streams via HTTP POST.
private final class NativePushToTalkStreamer: NSObject, URLSessionTaskDelegate {
    private let queue = DispatchQueue(label: "com.signaldirect.audio.talk", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var session: URLSession?
    private var uploadTask: URLSessionUploadTask?
    private var outputStream: OutputStream?
    private var active = false

    func start(urlString: String, userAgent: String) -> Bool {
        stop()
        guard let url = URL(string: urlString) else { return false }

        do {
            let avSession = AVAudioSession.sharedInstance()
            try avSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
            try avSession.setActive(true)
        } catch {
            return false
        }

        var inStream: InputStream?
        var outStream: OutputStream?
        Stream.getBoundStreams(withBufferSize: 8192, inputStream: &inStream, outputStream: &outStream)
        guard let boundIn = inStream, let boundOut = outStream else { return false }
        boundOut.open()
        self.outputStream = boundOut

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 0
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        self.session = s

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("audio/x-wav", forHTTPHeaderField: "Content-Type")
        req.httpBodyStream = boundIn

        let task = s.uploadTask(withStreamedRequest: req)
        self.uploadTask = task
        task.resume()

        let eng = AVAudioEngine()
        let inputNode = eng.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 8000,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            stop()
            return false
        }

        active = true
        // Write standard 44-byte RIFF/WAVE header (8kHz 16-bit mono PCM) on the writer queue
        let header = buildWavHeader(sampleRate: 8000, channels: 1, bitsPerSample: 16)
        queue.async { [weak self] in
            self?.writeBytes(header)
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self = self, self.active else { return }
            let ratio = 8000.0 / hwFormat.sampleRate
            let outFrames = AVAudioFrameCount(max(64, Int(Double(buffer.frameLength) * ratio) + 16))
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }

            var consumed = false
            var err: NSError?
            converter.convert(to: outBuf, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            let byteCount = Int(outBuf.frameLength) * 2
            if byteCount > 0, let int16Ptr = outBuf.int16ChannelData {
                let data = Data(bytes: int16Ptr[0], count: byteCount)
                self.queue.async { [weak self] in
                    self?.writeBytes(data)
                }
            }
        }

        do {
            try eng.start()
            self.engine = eng
            return true
        } catch {
            stop()
            return false
        }
    }

    func stop() {
        active = false
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        queue.async { [weak self] in
            self?.outputStream?.close()
            self?.outputStream = nil
            self?.uploadTask?.cancel()
            self?.uploadTask = nil
            self?.session?.invalidateAndCancel()
            self?.session = nil
        }
    }

    private func writeBytes(_ data: Data) {
        guard active, let out = outputStream, out.hasSpaceAvailable else { return }
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                _ = out.write(base, maxLength: data.count)
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    private func buildWavHeader(sampleRate: UInt32, channels: UInt16, bitsPerSample: UInt16) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample) / 8
        let blockAlign = channels * bitsPerSample / 8
        var d = Data(capacity: 44)
        d.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // RIFF
        appendLE(&d, UInt32(0x7FFFFFFF))
        d.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // WAVE
        d.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // fmt
        appendLE(&d, UInt32(16))
        appendLE(&d, UInt16(1))
        appendLE(&d, channels)
        appendLE(&d, sampleRate)
        appendLE(&d, byteRate)
        appendLE(&d, blockAlign)
        appendLE(&d, bitsPerSample)
        d.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // data
        appendLE(&d, UInt32(0x7FFFFFD8))
        return d
    }

    private func appendLE<T: FixedWidthInteger>(_ d: inout Data, _ v: T) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
}

private struct AacInputPacketContext {
    var dataPtr: UnsafeMutableRawPointer?
    var dataSize: UInt32
    var packetDesc: AudioStreamPacketDescription
    var consumed: Bool
}

private let aacConverterInputProc: AudioConverterComplexInputDataProc = {
    _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
    guard let userData = inUserData else {
        ioNumberDataPackets.pointee = 0
        return -1
    }
    let ctx = userData.assumingMemoryBound(to: AacInputPacketContext.self)
    if ctx.pointee.consumed || ctx.pointee.dataPtr == nil || ctx.pointee.dataSize == 0 {
        ioNumberDataPackets.pointee = 0
        return 0
    }
    ctx.pointee.consumed = true
    ioNumberDataPackets.pointee = 1
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = 0
    ioData.pointee.mBuffers.mData = ctx.pointee.dataPtr
    ioData.pointee.mBuffers.mDataByteSize = ctx.pointee.dataSize
    if let outDesc = outDataPacketDescription {
        outDesc.pointee = UnsafeMutablePointer(&ctx.pointee.packetDesc)
    }
    return noErr
}

/// Native Apple CoreAudio (AudioToolbox) ADTS AAC -> 16-bit LE PCM decoder.
/// Zero third-party dependencies; decodes embedded AAC frames from Blue Iris `/video/` and `/time/` streams.
private final class NativeAdtsAacDecoder {
    private static let sampleRates: [Double] = [
        96000, 88200, 64000, 48000, 44100, 32000,
        24000, 22050, 16000, 12000, 11025, 8000, 7350
    ]

    private var converter: AudioConverterRef?
    private var currentSampleRate: Double = 0
    private var currentChannels: UInt32 = 0
    private var pcmScratch = [UInt8](repeating: 0, count: 1024 * 2 * 2)

    func decodeAdtsPacket(_ bytes: [UInt8]) -> (pcm: [UInt8], sampleRate: Double, channels: UInt32)? {
        var outPcm = [UInt8]()
        var off = 0
        var lastSr: Double = currentSampleRate > 0 ? currentSampleRate : 16000
        var lastCh: UInt32 = currentChannels > 0 ? currentChannels : 1

        while off + 7 <= bytes.count {
            if bytes[off] != 0xFF || (bytes[off + 1] & 0xF0) != 0xF0 {
                off += 1
                continue
            }
            let protectionAbsent = (bytes[off + 1] & 0x01) != 0
            let headerLen = protectionAbsent ? 7 : 9
            let freqIdx = Int((bytes[off + 2] >> 2) & 0x0F)
            let sr = freqIdx < Self.sampleRates.count ? Self.sampleRates[freqIdx] : 16000
            let rawCh = UInt32(((bytes[off + 2] & 0x01) << 2) | ((bytes[off + 3] >> 6) & 0x03))
            let ch: UInt32 = rawCh == 2 ? 2 : 1
            let frameLen = (Int(bytes[off + 3] & 0x03) << 11)
                | (Int(bytes[off + 4]) << 3)
                | Int((bytes[off + 5] >> 5) & 0x07)

            if frameLen <= headerLen || off + frameLen > bytes.count {
                break
            }

            let rawStart = off + headerLen
            let rawLen = frameLen - headerLen
            off += frameLen
            lastSr = sr
            lastCh = ch

            ensureConverter(sampleRate: sr, channels: ch)
            guard let conv = converter else { continue }

            var rawFrame = Array(bytes[rawStart..<(rawStart + rawLen)])
            let outBytesPerFrame = Int(ch) * 2
            let maxOutBytes = 1024 * outBytesPerFrame
            if pcmScratch.count < maxOutBytes {
                pcmScratch = [UInt8](repeating: 0, count: maxOutBytes)
            }

            var outFrames: UInt32 = 1024
            let status: OSStatus = rawFrame.withUnsafeMutableBytes { inRaw in
                pcmScratch.withUnsafeMutableBytes { outRaw in
                    var ctx = AacInputPacketContext(
                        dataPtr: inRaw.baseAddress,
                        dataSize: UInt32(rawLen),
                        packetDesc: AudioStreamPacketDescription(
                            mStartOffset: 0,
                            mVariableFramesInPacket: 0,
                            mDataByteSize: UInt32(rawLen)
                        ),
                        consumed: false
                    )
                    var outBufList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: ch,
                            mDataByteSize: UInt32(maxOutBytes),
                            mData: outRaw.baseAddress
                        )
                    )
                    return AudioConverterFillComplexBuffer(
                        conv,
                        aacConverterInputProc,
                        &ctx,
                        &outFrames,
                        &outBufList,
                        nil
                    )
                }
            }

            if (status == noErr || status == 0) && outFrames > 0 {
                let producedBytes = min(Int(outFrames) * outBytesPerFrame, pcmScratch.count)
                outPcm.append(contentsOf: pcmScratch[0..<producedBytes])
            }
        }

        return outPcm.isEmpty ? nil : (outPcm, lastSr, lastCh)
    }

    private func ensureConverter(sampleRate: Double, channels: UInt32) {
        if converter != nil && abs(currentSampleRate - sampleRate) < 1.0 && currentChannels == channels {
            return
        }
        dispose()

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 2,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var newConv: AudioConverterRef?
        let rc = AudioConverterNew(&inDesc, &outDesc, &newConv)
        if rc == noErr {
            converter = newConv
            currentSampleRate = sampleRate
            currentChannels = channels
        }
    }

    func dispose() {
        if let conv = converter {
            AudioConverterDispose(conv)
            converter = nil
        }
        currentSampleRate = 0
        currentChannels = 0
    }

    deinit {
        dispose()
    }
}
