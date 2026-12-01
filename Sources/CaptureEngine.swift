import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

struct DisplayInfo: Codable {
    let index: Int
    let id: UInt32
    let name: String
    let width: Int
    let height: Int
    let originX: Double
    let originY: Double
    let isMain: Bool
}

struct StreamConfig: Codable {
    var displayIndex: Int = 0
    var width: Int = 1600
    var height: Int = 900
    var fps: Int = 60
    var bitrateMbps: Double = 10.0
    var audioEnabled: Bool = false
    var codec: String = "h264"     // "h264" | "hevc"
    var sharpText: Bool = false    // Retina 2x full-range sharp text capture
}

struct CaptureSnapshot {
    let isRunning: Bool
    let activeCodec: String
    let activeDisplayID: CGDirectDisplayID
    let activeDisplayBounds: CGRect
    let encodedWidth: Int
    let encodedHeight: Int
    let frameCount: UInt64
    let config: StreamConfig
}

final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "\(BookCastConfigStore.defaultBundleID).capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "\(BookCastConfigStore.defaultBundleID).audio", qos: .userInteractive)
    private let stateLock = NSLock()

    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private var activeCodec: String = "h264"
    private var currentConfig = StreamConfig()
    private var activeDisplayBounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var preferredDisplayID: CGDirectDisplayID?
    private var encodedWidth: Int = 0
    private var encodedHeight: Int = 0
    private var forceNextKeyframe = true
    private var isRunning = false
    private var frameCount: UInt64 = 0
    private var startMonotonic = DispatchTime.now().uptimeNanoseconds

    /// A captured frame that was not encoded because every viewer was back-pressured.
    /// Only the newest one is kept; it is encoded when a viewer drains (capture queue only).
    private struct HeldFrame {
        let imageBuffer: CVImageBuffer
        let pts: CMTime
        let duration: CMTime
        let tsMs: UInt32
    }
    private var heldFrame: HeldFrame?

    var onVideoPacket: ((Data) -> Void)?
    /// Asked on the capture queue before each frame is encoded. Returning false skips the
    /// encode, so backpressure never removes a frame the encoder has already referenced.
    var shouldEncodeVideoFrame: (() -> Bool)?
    var onAudioPacket: ((Data) -> Void)?
    var onStateChanged: (() -> Void)?

    override init() {
        super.init()
        let initial = BookCastConfigStore.shared.defaultStreamConfig()
        stateLock.lock()
        currentConfig = initial
        activeCodec = initial.codec
        stateLock.unlock()
    }

    func listDisplays() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let mainID = CGMainDisplayID()
        return ids.enumerated().map { idx, did in
            let b = CGDisplayBounds(did)
            let screen = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == did
            }
            let name = screen?.localizedName ?? "Display \(idx + 1)"
            return DisplayInfo(
                index: idx,
                id: did,
                name: name,
                width: Int(b.width),
                height: Int(b.height),
                originX: Double(b.origin.x),
                originY: Double(b.origin.y),
                isMain: did == mainID
            )
        }
    }

    func snapshot() -> CaptureSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return CaptureSnapshot(
            isRunning: isRunning,
            activeCodec: activeCodec,
            activeDisplayID: activeDisplayID,
            activeDisplayBounds: activeDisplayBounds,
            encodedWidth: encodedWidth,
            encodedHeight: encodedHeight,
            frameCount: frameCount,
            config: currentConfig
        )
    }

    func getActiveBounds() -> CGRect {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeDisplayBounds
    }

    func getConfig() -> StreamConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentConfig
    }

    func getActiveCodec() -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeCodec
    }

    func isCaptureRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRunning
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            self?.forceNextKeyframe = true
        }
    }

    /// Tells the engine a viewer has room again. If the newest captured frame was skipped
    /// under backpressure it is encoded now, so a screen that has since gone static does not
    /// leave viewers on a stale picture.
    func videoBacklogDrained() {
        queue.async { [weak self] in
            guard let self, let held = self.heldFrame, self.isCaptureRunning() else { return }
            if let gate = self.shouldEncodeVideoFrame, !gate() { return }
            self.heldFrame = nil
            self.encodeVideoFrame(held.imageBuffer, pts: held.pts, duration: held.duration, tsMs: held.tsMs)
        }
    }

    func updateConfig(_ mutate: (inout StreamConfig) -> Void, restartIfRunning: Bool = true) -> StreamConfig {
        stateLock.lock()
        mutate(&currentConfig)
        currentConfig.fps = max(15, min(120, currentConfig.fps))
        currentConfig.bitrateMbps = max(1.5, min(50.0, currentConfig.bitrateMbps))
        if currentConfig.codec.lowercased() != "hevc" {
            currentConfig.codec = "h264"
        } else {
            currentConfig.codec = "hevc"
        }
        let updated = currentConfig
        let running = isRunning
        stateLock.unlock()

        if running && restartIfRunning {
            queue.async { [weak self] in
                guard let self else { return }
                Task { await self.restartStreamAsync() }
            }
        } else {
            onStateChanged?()
        }
        return updated
    }

    func selectDisplay(byID displayID: CGDirectDisplayID?) {
        queue.async { [weak self] in
            guard let self else { return }
            self.preferredDisplayID = displayID
            self.stateLock.lock()
            if let targetID = displayID {
                let list = self.listDisplays()
                if let match = list.first(where: { $0.id == targetID }) {
                    self.currentConfig.displayIndex = match.index
                }
            } else {
                self.currentConfig.displayIndex = 0
            }
            let running = self.isRunning
            self.stateLock.unlock()
            if running {
                Task { await self.restartStreamAsync() }
            } else {
                self.onStateChanged?()
            }
        }
    }

    func start(config: StreamConfig? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if let cfg = config {
                self.stateLock.lock()
                self.currentConfig = cfg
                self.stateLock.unlock()
                self.preferredDisplayID = nil
            }
            Task {
                await self.restartStreamAsync()
            }
        }
    }

    func restart() {
        queue.async { [weak self] in
            guard let self else { return }
            Task {
                await self.restartStreamAsync()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.isRunning = false
            self.encodedWidth = 0
            self.encodedHeight = 0
            self.stateLock.unlock()
            self.heldFrame = nil

            let st = self.stream
            self.stream = nil
            Task {
                try? await st?.stopCapture()
            }
            if let sess = self.compressionSession {
                VTCompressionSessionInvalidate(sess)
                self.compressionSession = nil
            }
            self.onStateChanged?()
        }
    }

    static func probeVideoToolboxSupport() -> (h264: Bool, hevc: Bool) {
        func canCreate(_ codec: CMVideoCodecType) -> Bool {
            let spec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            ]
            var sess: VTCompressionSession?
            let st = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: 1280,
                height: 720,
                codecType: codec,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &sess
            )
            if let s = sess {
                VTCompressionSessionInvalidate(s)
            }
            return st == noErr && sess != nil
        }
        return (canCreate(kCMVideoCodecType_H264), canCreate(kCMVideoCodecType_HEVC))
    }

    private func restartStreamAsync() async {
        if let old = self.stream {
            try? await old.stopCapture()
            self.stream = nil
        }
        queue.async { [weak self] in
            self?.heldFrame = nil
        }
        if let sess = self.compressionSession {
            VTCompressionSessionInvalidate(sess)
            self.compressionSession = nil
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !content.displays.isEmpty else {
                fputs("[BookCast] No shareable displays available.\n", stderr)
                return
            }

            var cfg = self.stateLock.withLock { self.currentConfig }

            let scDisplay: SCDisplay
            if let pref = self.preferredDisplayID,
               let matchIdx = content.displays.firstIndex(where: { $0.displayID == pref }) {
                scDisplay = content.displays[matchIdx]
                cfg.displayIndex = matchIdx
            } else {
                let idx = max(0, min(cfg.displayIndex, content.displays.count - 1))
                scDisplay = content.displays[idx]
                cfg.displayIndex = idx
            }

            let bounds = CGDisplayBounds(scDisplay.displayID)

            // Preserve target display aspect ratio (even dimensions required for H.264/HEVC)
            let aspect = Double(scDisplay.width) / max(1.0, Double(scDisplay.height))
            let reqW: Int
            let reqH: Int
            if cfg.sharpText || cfg.width == 0 {
                // Native 2x Retina pixel capture capped cleanly to 3K mobile OLED envelope
                reqW = min(3072, max(1920, scDisplay.width * 2))
                reqH = min(1920, max(1080, scDisplay.height * 2))
            } else {
                reqW = cfg.width
                reqH = cfg.height
            }

            var outW = max(640, min(3840, reqW))
            var outH = Int((Double(outW) / aspect).rounded())
            if outH > reqH && reqH >= 480 {
                outH = reqH
                outW = Int((Double(outH) * aspect).rounded())
            }
            outW = (outW / 2) * 2
            outH = (outH / 2) * 2

            let clampedFps = max(15, min(120, cfg.fps))
            cfg.fps = clampedFps

            // Exclude our own Privacy Curtain windows if any (also marked sharingType = .none)
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let excluded = content.windows.filter { $0.owningApplication?.processID == ownPID }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)

            let scCfg = SCStreamConfiguration()
            scCfg.width = outW
            scCfg.height = outH
            scCfg.scalesToFit = true
            scCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clampedFps))
            scCfg.queueDepth = clampedFps >= 90 ? 4 : 3
            scCfg.showsCursor = true
            // Full-range NV12 when Sharp Text is enabled for crisp dark-mode terminal/IDE subpixel edges
            scCfg.pixelFormat = cfg.sharpText
                ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            scCfg.capturesAudio = cfg.audioEnabled
            if cfg.audioEnabled {
                scCfg.sampleRate = 48000
                scCfg.channelCount = 2
                scCfg.excludesCurrentProcessAudio = true
            }

            let effectiveBitrate = cfg.sharpText
                ? max(cfg.bitrateMbps, 20.0)
                : cfg.bitrateMbps

            try self.setupEncoder(
                width: Int32(outW),
                height: Int32(outH),
                fps: clampedFps,
                bitrateMbps: effectiveBitrate,
                requestedCodec: cfg.codec,
                sharpText: cfg.sharpText
            )

            let newStream = SCStream(filter: filter, configuration: scCfg, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
            if cfg.audioEnabled {
                try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.audioQueue)
            }
            try await newStream.startCapture()
            self.stream = newStream

            let resolvedCodec: String = self.stateLock.withLock {
                self.currentConfig = cfg
                self.activeDisplayID = scDisplay.displayID
                self.activeDisplayBounds = bounds
                self.encodedWidth = outW
                self.encodedHeight = outH
                self.isRunning = true
                return self.activeCodec
            }

            self.forceNextKeyframe = true
            self.startMonotonic = DispatchTime.now().uptimeNanoseconds
            fputs("[BookCast] Capture started: display=\(cfg.displayIndex) id=\(scDisplay.displayID) (\(scDisplay.width)x\(scDisplay.height)) -> \(outW)x\(outH)@\(clampedFps)fps codec=\(resolvedCodec) \(effectiveBitrate)Mbps sharp=\(cfg.sharpText) audio=\(cfg.audioEnabled)\n", stderr)
            self.onStateChanged?()
        } catch {
            self.stateLock.withLock {
                self.isRunning = false
            }
            fputs("[BookCast] Failed to start capture: \(error)\n", stderr)
            self.onStateChanged?()
        }
    }

    private func setupEncoder(width: Int32, height: Int32, fps: Int, bitrateMbps: Double, requestedCodec: String, sharpText: Bool) throws {
        let wantHEVC = (requestedCodec.lowercased() == "hevc")
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]

        var session: VTCompressionSession?
        var resolvedCodec = wantHEVC ? "hevc" : "h264"
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: wantHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )

        if (status != noErr || session == nil) && wantHEVC {
            fputs("[BookCast] HEVC VTCompressionSessionCreate failed (\(status)); falling back to H.264\n", stderr)
            resolvedCodec = "h264"
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: encoderSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
        }

        guard status == noErr, let sess = session else {
            throw NSError(domain: "BookCast.VT", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed (\(status))"])
        }

        stateLock.lock()
        self.activeCodec = resolvedCodec
        stateLock.unlock()

        let bitrateBps = Int(max(1.5, min(50.0, bitrateMbps)) * 1_000_000)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        if resolvedCodec == "hevc" {
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        if sharpText {
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: 0.85))
        }
        let byteLimit = max(300_000, (bitrateBps / 8) * 3 / 2)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: byteLimit), NSNumber(value: 1.0)] as CFArray)
        VTCompressionSessionPrepareToEncodeFrames(sess)
        self.compressionSession = sess
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.lock()
        isRunning = false
        stateLock.unlock()
        fputs("[BookCast] Stream stopped with error: \(error)\n", stderr)
        onStateChanged?()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard isCaptureRunning() else { return }
        if type == .screen {
            handleVideoSample(sampleBuffer)
        } else if type == .audio {
            handleAudioSample(sampleBuffer)
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        guard compressionSession != nil,
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)
        let tsMs = UInt32(truncatingIfNeeded: (DispatchTime.now().uptimeNanoseconds &- startMonotonic) / 1_000_000)

        // Drop before encoding, not after: when every viewer is saturated the frame is held
        // back un-encoded (a pending keyframe request stays pending) and replaced by the
        // next capture, so the encoder never references a frame the viewers did not get.
        if let gate = shouldEncodeVideoFrame, !gate() {
            heldFrame = HeldFrame(imageBuffer: imageBuffer, pts: pts, duration: dur, tsMs: tsMs)
            return
        }
        heldFrame = nil
        encodeVideoFrame(imageBuffer, pts: pts, duration: dur, tsMs: tsMs)
    }

    /// Encodes one frame on the capture queue.
    private func encodeVideoFrame(_ imageBuffer: CVImageBuffer, pts: CMTime, duration dur: CMTime, tsMs: UInt32) {
        guard let sess = compressionSession else { return }
        var frameProps: CFDictionary?
        if forceNextKeyframe {
            forceNextKeyframe = false
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }

        let width = UInt16(CVPixelBufferGetWidth(imageBuffer))
        let height = UInt16(CVPixelBufferGetHeight(imageBuffer))
        let isHEVC = (getActiveCodec() == "hevc")

        VTCompressionSessionEncodeFrame(
            sess,
            imageBuffer: imageBuffer,
            presentationTimeStamp: pts,
            duration: dur,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedBuffer in
            guard let self, status == noErr, let sb = encodedBuffer else { return }
            self.emitEncodedVideo(sb, width: width, height: height, tsMs: tsMs, isHEVC: isHEVC)
        }
    }

    private func emitEncodedVideo(_ sampleBuffer: CMSampleBuffer, width: UInt16, height: UInt16, tsMs: UInt32, isHEVC: Bool) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        var packet = Data()
        packet.reserveCapacity(32768)
        // Binary header: [0x01=H264 | 0x03=HEVC][isKey:u8][tsMs:u32BE][width:u16BE][height:u16BE]
        packet.append(isHEVC ? 0x03 : 0x01)
        packet.append(isKeyframe ? 1 : 0)
        var tsBE = tsMs.bigEndian
        var wBE = width.bigEndian
        var hBE = height.bigEndian
        withUnsafeBytes(of: &tsBE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &wBE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &hBE) { packet.append(contentsOf: $0) }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

        // Prepend parameter sets (SPS/PPS for H.264; VPS/SPS/PPS for HEVC) on every keyframe
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count: Int = 0
            if isHEVC {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let p = ptr, size > 0 {
                        packet.append(contentsOf: startCode)
                        packet.append(p, count: size)
                    }
                }
            } else {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let p = ptr, size > 0 {
                        packet.append(contentsOf: startCode)
                        packet.append(p, count: size)
                    }
                }
            }
        }

        // Convert AVCC/HVCC length-prefixed NALUs -> Annex-B
        var totalLength: Int = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLength, dataPointerOut: &dataPtr) == noErr,
              let rawPtr = dataPtr, totalLength > 4 else { return }

        var offset = 0
        while offset + 4 <= totalLength {
            var naluLen: UInt32 = 0
            memcpy(&naluLen, rawPtr.advanced(by: offset), 4)
            naluLen = CFSwapInt32BigToHost(naluLen)
            offset += 4
            let len = Int(naluLen)
            if len <= 0 || offset + len > totalLength { break }
            packet.append(contentsOf: startCode)
            rawPtr.advanced(by: offset).withMemoryRebound(to: UInt8.self, capacity: len) { u8 in
                packet.append(u8, count: len)
            }
            offset += len
        }

        stateLock.lock()
        frameCount &+= 1
        stateLock.unlock()
        onVideoPacket?(packet)
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        let sampleRate = UInt32(asbd.mSampleRate)
        let channels = Int(asbd.mChannelsPerFrame)
        guard channels >= 1 && channels <= 2 else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * max(0, channels - 1)
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)

        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &ablSize,
            bufferListOut: ablPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard st == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard let first = buffers.first, let d0 = first.mData else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard isFloat else { return }

        var packet = Data()
        packet.append(0x02)
        var srBE = sampleRate.bigEndian
        withUnsafeBytes(of: &srBE) { packet.append(contentsOf: $0) }
        packet.append(UInt8(channels))

        if isNonInterleaved && buffers.count >= 2, let d1 = buffers[1].mData {
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let ch0 = d0.assumingMemoryBound(to: Float.self)
            let ch1 = d1.assumingMemoryBound(to: Float.self)
            packet.reserveCapacity(6 + frames * 4)
            for i in 0..<frames {
                var s0 = Int16(max(-1.0, min(1.0, ch0[i])) * 32767.0).littleEndian
                var s1 = Int16(max(-1.0, min(1.0, ch1[i])) * 32767.0).littleEndian
                withUnsafeBytes(of: &s0) { packet.append(contentsOf: $0) }
                withUnsafeBytes(of: &s1) { packet.append(contentsOf: $0) }
            }
        } else {
            let samples = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let fp = d0.assumingMemoryBound(to: Float.self)
            packet.reserveCapacity(6 + samples * 2)
            for i in 0..<samples {
                var s = Int16(max(-1.0, min(1.0, fp[i])) * 32767.0).littleEndian
                withUnsafeBytes(of: &s) { packet.append(contentsOf: $0) }
            }
        }

        onAudioPacket?(packet)
    }
}
