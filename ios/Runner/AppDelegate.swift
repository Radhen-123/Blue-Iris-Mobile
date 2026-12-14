import Foundation
import Flutter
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

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    func disposeAll() {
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

        if !everRenderedFrame {
            emitEvent(["streamId": streamId, "type": "status", "status": "Connecting…"])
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
        guard !disposed else { return }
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
                rxBuffer.removeFirst(size)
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
                if rem >= 2 {
                    let flags = payload[payload.index(payload.startIndex, offsetBy: 1)]
                    let isRec = (flags & 0x02) != 0
                    let isMotion = (flags & 0x04) != 0
                    let isTrig = (flags & 0x08) != 0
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
}
