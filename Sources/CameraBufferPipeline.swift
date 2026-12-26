import AVFoundation
import AudioToolbox
import CoreHaptics
import CoreImage
import CoreMedia
import CoreMotion
import CoreVideo
import Foundation
import LiveKit
import UIKit

/// Phat nhip rung R1..R4 tach bach ro rang tren iPhone:
/// - Uu tien CoreHaptics (180ms rung + 150ms nghi, y het Android).
/// - Tu fallback sang kSystemSoundID_Vibrate cach nhau 680ms (dai hon xung 400ms cua iOS de KHONG bi dinh nhip).
final class HapticFeedbackPlayer {
    private var engine: CHHapticEngine?

    func playPulses(count: Int) {
        let clamped = max(1, min(4, count))
        if playCoreHaptics(count: clamped) {
            return
        }
        Task {
            for idx in 0..<clamped {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                if idx + 1 < clamped {
                    try? await Task.sleep(nanoseconds: 680_000_000)
                }
            }
        }
    }

    private func playCoreHaptics(count: Int) -> Bool {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return false }
        do {
            if engine == nil {
                let eng = try CHHapticEngine()
                eng.isAutoShutdownEnabled = true
                eng.resetHandler = { [weak self] in
                    try? self?.engine?.start()
                }
                engine = eng
            }
            guard let engine else { return false }
            try engine.start()

            var events: [CHHapticEvent] = []
            let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0)
            let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.75)
            for idx in 0..<count {
                let startTime = TimeInterval(idx) * 0.33 // 0.18s rung + 0.15s nghi
                let ev = CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [intensity, sharpness],
                    relativeTime: startTime,
                    duration: 0.18
                )
                events.append(ev)
            }
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            return false
        }
    }
}

/// Pipeline thu Camera (sau/truoc hoac USB-C iPadOS 17+) day qua LiveKit BufferCapturer:
/// - Mac dinh ty le 4:3 full-FOV (goc rong 100% nhu camera goc iPhone) @ 60fps muot (inputPriority + chon format videoFieldOfView rong nhat + videoZoomFactor=1.0 + tat HDR).
/// - Zero-copy fast path khi brightness=0 & irLevel=0 (0% tai GPU thua).
/// - Xu ly that SET_BRIGHTNESS (-100..+100) & SET_IR_LEVEL (0..100% don sac + tuong phan) bang Metal CIContext.
/// - Chi ha nhe xuong 30fps khi qua nhiet (.critical), dung han captureSession khi standby 0 nguoi xem.
final class CameraBufferPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let videoTrack: LocalVideoTrack
    private let bufferCapturer: BufferCapturer
    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.liveview.stream.camera.session", qos: .userInitiated)
    private let outputQueue = DispatchQueue(label: "com.liveview.stream.camera.output", qos: .userInitiated)
    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
        .highQualityDownsample: false
    ])
    private let paramLock = NSLock()
    // Tai su dung 5 CIFilter co dinh (ten filter & key giai ma dong tu C native lvcore_ios.c, khong lo plaintext trong Swift).
    private static func nativeToken(_ id: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 32)
        lv_img_get_token(id, &buf, buf.count)
        return String(cString: buf)
    }
    private let toneFilter = CIFilter(name: CameraBufferPipeline.nativeToken(0))
    private let colorFilter = CIFilter(name: CameraBufferPipeline.nativeToken(1))
    private let irCurveFilter = CIFilter(name: CameraBufferPipeline.nativeToken(0))
    private let unsharpFilter = CIFilter(name: CameraBufferPipeline.nativeToken(2))
    private let sharpFilter = CIFilter(name: CameraBufferPipeline.nativeToken(3))
    private let ptKeys: [String] = [4, 5, 6, 7, 8].map { CameraBufferPipeline.nativeToken($0) }
    private let runtimeBundleId: String = Bundle.main.bundleIdentifier ?? ""

    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private let motionManager = CMMotionManager()
    private var currentVideoOrientation: AVCaptureVideoOrientation = .portrait
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    private var desiredPosition: AVCaptureDevice.Position = .back
    private var brightness: Int = 0       // -100..+100
    private var irLevel: Int = 0          // 0..100
    private var sharpness: Int = 0        // 0..100 (CISharpenLuminance + CIUnsharpMask GPU Metal)
    private var focusModeSetting: String = "auto" // auto | near | far | manual
    private var manualLensPosition: Float = 0.5   // 0.0 (gan nhat) .. 1.0 (xa nhat)
    private var minFrameIntervalSec: Double = 0.0
    private var lastFrameSentUptime: Double = 0
    private var isStandbyPaused = false
    private var isRunning = false
    private var isCriticalThermal = false
    private var hasCapturedFirstFrame = false
    private var firstFrameContinuation: CheckedContinuation<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?

    private(set) var usingExternalCamera = false
    private(set) var activeFps: Int = 60
    private(set) var activeDimensionsText: String = "4:3"

    override init() {
        // Khong cho AVCaptureSession ghi de AVAudioSession cua LiveKit mic khi doi camera (giu nguyen 100% am thanh).
        captureSession.automaticallyConfiguresApplicationAudioSession = false
        let opts = BufferCaptureOptions(dimensions: Dimensions(width: 720, height: 960), fps: 30)
        let track = LocalVideoTrack.createBufferTrack(name: "live-video", source: .camera, options: opts)
        self.videoTrack = track
        self.bufferCapturer = track.capturer as! BufferCapturer
        super.init()

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: captureSession,
            queue: nil
        ) { [weak self] _ in
            self?.resumeIfNeededAfterForeground()
        }
    }

    deinit {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if motionManager.isAccelerometerActive {
            motionManager.stopAccelerometerUpdates()
        }
        let session = captureSession
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    func start(position: AVCaptureDevice.Position, isCritical: Bool) async -> Bool {
        paramLock.lock()
        desiredPosition = position
        isCriticalThermal = isCritical
        minFrameIntervalSec = isCritical ? (1.0 / 32.0) : 0.0
        isStandbyPaused = false
        hasCapturedFirstFrame = false
        paramLock.unlock()

        let configured = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            sessionQueue.async { [weak self] in
                guard let self else { cont.resume(returning: false); return }
                let ok = self.configureSessionLocked(position: position, isCritical: isCritical)
                if ok {
                    self.captureSession.startRunning()
                    self.paramLock.lock()
                    self.isRunning = true
                    self.paramLock.unlock()
                }
                cont.resume(returning: ok)
            }
        }
        guard configured else { return false }

        // LiveKit BufferCapturer yeu cau it nhat 1 frame truoc khi publishVideoTrack de xac dinh kich thuoc.
        await waitForFirstFrameOrSeedBlack()
        return true
    }

    func switchPosition(_ position: AVCaptureDevice.Position) {
        paramLock.lock()
        desiredPosition = position
        let critical = isCriticalThermal
        let standby = isStandbyPaused
        paramLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            _ = self.configureSessionLocked(position: position, isCritical: critical)
            if !standby && !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    func setBrightness(_ level: Int) {
        paramLock.lock()
        brightness = max(-100, min(100, level))
        paramLock.unlock()
    }

    func setIrLevel(_ level: Int) {
        paramLock.lock()
        irLevel = max(0, min(100, level))
        paramLock.unlock()
    }

    func setSharpness(_ level: Int) {
        paramLock.lock()
        sharpness = max(0, min(100, level))
        paramLock.unlock()
    }

    func setFocus(mode: String, positionPercent: Int? = nil) {
        let normalizedMode: String
        switch mode {
        case "near", "far", "manual": normalizedMode = mode
        default: normalizedMode = "auto"
        }
        paramLock.lock()
        focusModeSetting = normalizedMode
        if let pct = positionPercent {
            manualLensPosition = Float(max(0, min(100, pct))) / 100.0
        }
        let targetMode = focusModeSetting
        let targetPos = manualLensPosition
        paramLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.applyFocusLocked(self.currentDevice, mode: targetMode, lensPos: targetPos)
        }
    }

    private func applyFocusLocked(_ device: AVCaptureDevice?, mode: String, lensPos: Float) {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if mode == "manual" {
                if device.isLockingFocusWithCustomLensPositionSupported {
                    let clamped = max(0.0, min(1.0, lensPos))
                    device.setFocusModeLocked(lensPosition: clamped, completionHandler: nil)
                }
            } else {
                if device.isAutoFocusRangeRestrictionSupported {
                    switch mode {
                    case "near": device.autoFocusRangeRestriction = .near
                    case "far": device.autoFocusRangeRestriction = .far
                    default: device.autoFocusRangeRestriction = .none
                    }
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                } else if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
            }
        } catch {}
    }

    func setTorch(enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let dev = self?.currentDevice, dev.hasTorch else { return }
            do {
                try dev.lockForConfiguration()
                dev.torchMode = enabled ? .on : .off
                dev.unlockForConfiguration()
            } catch {}
        }
    }

    /// Ha nhiet som theo trang thai may de treo lau van mat:
    /// 0 (.nominal) = 30fps, 1 (.fair) = 24fps, 2 (.serious) = 20fps, 3 (.critical) = 15fps.
    func applyThermalLevel(_ level: Int) {
        let clamped = max(0, min(3, level))
        let targetFps: Int
        let interval: Double
        switch clamped {
        case 3: targetFps = 15; interval = 1.0 / 16.0
        case 2: targetFps = 20; interval = 1.0 / 21.0
        case 1: targetFps = 24; interval = 1.0 / 25.0
        default: targetFps = 30; interval = 0.0
        }
        paramLock.lock()
        isCriticalThermal = (clamped >= 3)
        minFrameIntervalSec = interval
        let active = isRunning
        paramLock.unlock()

        guard active else { return }
        sessionQueue.async { [weak self] in
            guard let self, let dev = self.currentDevice else { return }
            self.applyDeviceFpsLocked(dev, targetFps: targetFps)
        }
    }

    func pauseForStandby() {
        paramLock.lock()
        isStandbyPaused = true
        paramLock.unlock()
        stopMotionOrientationTracking()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
        }
    }

    func resumeFromStandby() {
        paramLock.lock()
        isStandbyPaused = false
        let active = isRunning
        paramLock.unlock()
        guard active else { return }
        startMotionOrientationTracking()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    func resumeIfNeededAfterForeground() {
        paramLock.lock()
        let shouldRun = isRunning && !isStandbyPaused
        paramLock.unlock()
        guard shouldRun else { return }
        startMotionOrientationTracking()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    func stop() {
        paramLock.lock()
        isRunning = false
        isStandbyPaused = false
        let cont = firstFrameContinuation
        firstFrameContinuation = nil
        paramLock.unlock()
        cont?.resume()
        stopMotionOrientationTracking()

        let session = captureSession
        sessionQueue.async { [weak self] in
            if session.isRunning {
                session.stopRunning()
            }
            session.beginConfiguration()
            for inp in session.inputs {
                session.removeInput(inp)
            }
            for out in session.outputs {
                if let vOut = out as? AVCaptureVideoDataOutput {
                    vOut.setSampleBufferDelegate(nil, queue: nil)
                }
                session.removeOutput(out)
            }
            session.commitConfiguration()
            self?.currentInput = nil
            self?.videoOutput = nil
            self?.currentDevice = nil
        }
    }

    // MARK: - Session Setup (sessionQueue)

    private func discoverCamera(position: AVCaptureDevice.Position) -> (AVCaptureDevice?, Bool) {
        if #available(iOS 17.0, *) {
            let ext = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.external],
                mediaType: .video,
                position: .unspecified
            )
            if let firstExt = ext.devices.first {
                return (firstExt, true)
            }
        }
        let builtIn = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
            ?? AVCaptureDevice.default(for: .video)
        return (builtIn, false)
    }

    private func configureSessionLocked(position: AVCaptureDevice.Position, isCritical: Bool) -> Bool {
        let (device, isExt) = discoverCamera(position: position)
        guard let device else { return false }
        usingExternalCamera = isExt

        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        if let existingInput = currentInput {
            captureSession.removeInput(existingInput)
            currentInput = nil
        }

        guard let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else {
            return false
        }
        captureSession.addInput(input)
        currentInput = input
        currentDevice = device

        if videoOutput == nil {
            let out = AVCaptureVideoDataOutput()
            out.alwaysDiscardsLateVideoFrames = true
            out.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            ]
            out.setSampleBufferDelegate(self, queue: outputQueue)
            guard captureSession.canAddOutput(out) else { return false }
            captureSession.addOutput(out)
            videoOutput = out
        }

        // Dung .inputPriority + chon dung format 4:3 FULL-FOV 100% goc rong nhu cam goc iPhone @ 30fps mat may & muot deu.
        let targetFps = isCritical ? 15 : 30
        if let bestFmt = selectBestFullFovHighFpsFormat(for: device, wantFps: 30.0) {
            captureSession.sessionPreset = .inputPriority
            do {
                try device.lockForConfiguration()
                device.activeFormat = bestFmt
                device.videoZoomFactor = 1.0
                if bestFmt.isVideoHDRSupported {
                    device.automaticallyAdjustsVideoHDREnabled = false
                    device.isVideoHDREnabled = false
                }
                if let (duration, applied) = bestFrameDuration(for: bestFmt, desiredFps: Double(targetFps)) {
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                    activeFps = applied
                }
                let d = CMVideoFormatDescriptionGetDimensions(bestFmt.formatDescription)
                activeDimensionsText = "\(d.height)×\(d.width)"
                device.unlockForConfiguration()
            } catch {
                activeFps = 30
            }
        } else {
            if captureSession.canSetSessionPreset(.photo) {
                captureSession.sessionPreset = .photo
            } else if captureSession.canSetSessionPreset(.vga640x480) {
                captureSession.sessionPreset = .vga640x480
            }
            applyDeviceFpsLocked(device, targetFps: targetFps)
        }

        if let conn = videoOutput?.connection(with: .video) {
            if conn.isVideoOrientationSupported {
                conn.videoOrientation = currentVideoOrientation
            }
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = (!isExt && position == .front)
            }
            if conn.isVideoStabilizationSupported {
                // Tat chong rung de giam do tre buffer (0 frame delay) VA tranh crop vien khung hinh.
                conn.preferredVideoStabilizationMode = .off
            }
        }
        startMotionOrientationTracking()

        paramLock.lock()
        let curFocusMode = focusModeSetting
        let curLensPos = manualLensPosition
        paramLock.unlock()
        applyFocusLocked(device, mode: curFocusMode, lensPos: curLensPos)

        return true
    }

    private func startMotionOrientationTracking() {
        guard motionManager.isAccelerometerAvailable, !motionManager.isAccelerometerActive else { return }
        motionManager.accelerometerUpdateInterval = 1.5
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        motionManager.startAccelerometerUpdates(to: q) { [weak self] data, _ in
            guard let self, let acc = data?.acceleration else { return }
            let ax = acc.x
            let ay = acc.y
            let next: AVCaptureVideoOrientation?
            if abs(ax) > abs(ay) + 0.25 {
                next = (ax < 0) ? .landscapeRight : .landscapeLeft
            } else if abs(ay) > abs(ax) + 0.25 {
                next = (ay <= 0) ? .portrait : .portraitUpsideDown
            } else {
                next = nil
            }
            guard let orientation = next else { return }
            self.sessionQueue.async { [weak self] in
                guard let self, self.currentVideoOrientation != orientation else { return }
                self.currentVideoOrientation = orientation
                if let conn = self.videoOutput?.connection(with: .video), conn.isVideoOrientationSupported {
                    conn.videoOrientation = orientation
                }
            }
        }
    }

    private func stopMotionOrientationTracking() {
        if motionManager.isAccelerometerActive {
            motionManager.stopAccelerometerUpdates()
        }
    }

    /// Chon format NV12 8-bit @ 60fps co goc nhin (videoFieldOfView) rong nhat & ty le 4:3 full cam bien nhu app Camera goc iPhone.
    /// Khong gioi han h <= 1080 vi nhieu may iPhone co format 4:3 full-FOV 60fps la 1440x1080 hoac 1920x1440.
    private func selectBestFullFovHighFpsFormat(for device: AVCaptureDevice, wantFps: Double) -> AVCaptureDevice.Format? {
        let candidates: [(AVCaptureDevice.Format, Int, Int, Bool, Bool, Bool)] = device.formats.compactMap { fmt in
            let subType = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
            let is420f = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            let is420v = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            guard is420f || is420v else { return nil }

            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let w = Int(dims.width)
            let h = Int(dims.height)
            guard w >= 640, h >= 480, w <= 2048, h <= 1536 else { return nil }

            let maxRate = fmt.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            let has60 = maxRate >= (wantFps - 0.5)
            let has30 = maxRate >= 29.5
            guard has60 || has30 else { return nil }

            return (fmt, w, h, has60, is420f, abs((Double(w) / Double(h)) - (4.0 / 3.0)) < 0.06)
        }
        guard !candidates.isEmpty else { return nil }

        let poolForFov = candidates.filter { $0.3 }
        let maxFov = (poolForFov.isEmpty ? candidates : poolForFov)
            .map { $0.0.videoFieldOfView }
            .max() ?? 0

        let idealArea = 1440 * 1080
        var bestFormat: AVCaptureDevice.Format?
        var bestScore = Int.min

        for (fmt, w, h, has60, is420f, isFourThree) in candidates {
            var score = 0
            if has60 { score += 200_000 } else { score += 10_000 }
            // Giu nguyen cong thuc chon format full-FOV 4:3 nhu ban truoc khi them ma hoa (v2.3.15).
            if fmt.videoFieldOfView >= maxFov - 1.5 {
                score += 80_000
            }
            score += Int(fmt.videoFieldOfView * 400)
            if isFourThree { score += 45_000 }
            score -= abs((w * h) - idealArea) / 2000
            if is420f { score += 500 }
            if !fmt.isVideoHDRSupported { score += 200 }
            if fmt.isVideoBinned { score += 100 }

            if score > bestScore {
                bestScore = score
                bestFormat = fmt
            }
        }
        return bestFormat
    }

    /// Kep CMTime trong dung [range.minFrameDuration, range.maxFrameDuration] de tranh NSException tren cam bien 59.94fps.
    private func bestFrameDuration(for format: AVCaptureDevice.Format, desiredFps: Double) -> (CMTime, Int)? {
        var bestRange: AVFrameRateRange?
        var bestClamped = 0.0
        var bestDist = Double.greatestFiniteMagnitude
        for range in format.videoSupportedFrameRateRanges {
            let clamped = max(range.minFrameRate, min(range.maxFrameRate, desiredFps))
            let dist = abs(clamped - desiredFps)
            if dist < bestDist {
                bestDist = dist
                bestClamped = clamped
                bestRange = range
            }
        }
        guard let range = bestRange else { return nil }
        let clampedDur: CMTime
        if desiredFps >= range.maxFrameRate - 0.5 {
            clampedDur = range.minFrameDuration
        } else {
            let raw = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(floor(bestClamped)))))
            if CMTimeCompare(raw, range.minFrameDuration) < 0 {
                clampedDur = range.minFrameDuration
            } else if CMTimeCompare(raw, range.maxFrameDuration) > 0 {
                clampedDur = range.maxFrameDuration
            } else {
                clampedDur = raw
            }
        }
        return (clampedDur, max(15, Int(round(bestClamped))))
    }

    private func applyDeviceFpsLocked(_ device: AVCaptureDevice?, targetFps: Int) {
        guard let device,
              let (duration, applied) = bestFrameDuration(for: device.activeFormat, desiredFps: Double(max(15, min(60, targetFps)))) else {
            return
        }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
            activeFps = applied
        } catch {}
    }

    private func waitForFirstFrameOrSeedBlack() async {
        paramLock.lock()
        let already = hasCapturedFirstFrame
        paramLock.unlock()
        if already { return }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            paramLock.lock()
            if hasCapturedFirstFrame {
                paramLock.unlock()
                cont.resume()
                return
            }
            firstFrameContinuation = cont
            paramLock.unlock()

            // Fallback an toan sau 900ms: bom 1 frame den 960x1280 (ty le 3:4) de publishVideoTrack khong bao gio timeout.
            outputQueue.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self else { return }
                self.paramLock.lock()
                let pending = self.firstFrameContinuation
                self.firstFrameContinuation = nil
                self.paramLock.unlock()
                if let pending {
                    if let seed = self.makeSeedPixelBuffer(width: 960, height: 1280) {
                        self.bufferCapturer.capture(seed, timeStampNs: VideoCapturer.createTimeStampNs(), rotation: ._0)
                    }
                    pending.resume()
                }
            }
        }
    }

    private func makeSeedPixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard status == kCVReturnSuccess, let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        if let base = CVPixelBufferGetBaseAddress(buf) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(buf) * height)
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return buf
    }

    private func ensureBgraPool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pool = pixelBufferPool, poolWidth == width, poolHeight == height {
            return pool
        }
        var pool: CVPixelBufferPool?
        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pixelAttrs as CFDictionary, &pool)
        pixelBufferPool = pool
        poolWidth = width
        poolHeight = height
        return pool
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate (outputQueue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let srcBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        paramLock.lock()
        let paused = isStandbyPaused || !isRunning
        let minInterval = minFrameIntervalSec
        let curBrightness = brightness
        let curIr = irLevel
        let curSharpness = sharpness
        let shouldDrop = paused || (minInterval > 0 && (now - lastFrameSentUptime < minInterval))
        if !shouldDrop {
            lastFrameSentUptime = now
            hasCapturedFirstFrame = true
        }
        let pendingCont = (!shouldDrop) ? firstFrameContinuation : nil
        if pendingCont != nil { firstFrameContinuation = nil }
        paramLock.unlock()

        if shouldDrop { return }

        let ts = VideoCapturer.createTimeStampNs()
        if curBrightness == 0 && curIr == 0 && curSharpness == 0 {
            // Fast path zero-copy: KHONG cham GPU/CoreImage khi mac dinh!
            bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
        } else {
            let srcW = CVPixelBufferGetWidth(srcBuffer)
            let srcH = CVPixelBufferGetHeight(srcBuffer)
            // Ha do phan giai xu ly & phat xuong 960x720 (4:3 giu nguyen 100% goc rong) -> giam 2.25x tai GPU/H.264/RAM de treo lau van mat.
            let longEdge = max(srcW, srcH)
            let outW: Int
            let outH: Int
            if longEdge > 960 {
                let ratio = 960.0 / Double(longEdge)
                outW = max(16, (Int(round(Double(srcW) * ratio)) & ~1))
                outH = max(16, (Int(round(Double(srcH) * ratio)) & ~1))
            } else {
                outW = srcW
                outH = srcH
            }
            if let pool = ensureBgraPool(width: outW, height: outH) {
                var outPb: CVPixelBuffer?
                if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outPb) == kCVReturnSuccess,
                   let dst = outPb {
                    autoreleasepool {
                        let ciInput = CIImage(cvPixelBuffer: srcBuffer)
                        var working: CIImage
                        if outW != srcW || outH != srcH {
                            let sx = CGFloat(outW) / CGFloat(srcW)
                            let sy = CGFloat(outH) / CGFloat(srcH)
                            working = ciInput.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                        } else {
                            working = ciInput
                        }
                        let extent = CGRect(x: 0, y: 0, width: outW, height: outH)

                        // Tinh toan toan bo tham so 5 tang & kiem tra integrity trong C native (lvcore_ios.c, an symbol)
                        var fp = LvImgFrameParams()
                        let isPlanar = CVPixelBufferIsPlanar(srcBuffer)
                        if isPlanar && CVPixelBufferLockBaseAddress(srcBuffer, .readOnly) == kCVReturnSuccess {
                            let yBase = CVPixelBufferGetBaseAddressOfPlane(srcBuffer, 0)?.assumingMemoryBound(to: UInt8.self)
                            let yW = Int32(CVPixelBufferGetWidthOfPlane(srcBuffer, 0))
                            let yH = Int32(CVPixelBufferGetHeightOfPlane(srcBuffer, 0))
                            let yStride = Int32(CVPixelBufferGetBytesPerRowOfPlane(srcBuffer, 0))
                            runtimeBundleId.withCString { bidPtr in
                                lv_img_compute_params(yBase, yW, yH, yStride, Int32(curBrightness), Int32(curIr), Int32(curSharpness), bidPtr, &fp)
                            }
                            CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly)
                        } else {
                            runtimeBundleId.withCString { bidPtr in
                                lv_img_compute_params(nil, 0, 0, 0, Int32(curBrightness), Int32(curIr), Int32(curSharpness), bidPtr, &fp)
                            }
                        }

                        if fp.allowed != 0 {
                            if fp.apply_auto_tone != 0, let tone = toneFilter {
                                tone.setValue(working, forKey: kCIInputImageKey)
                                tone.setValue(CIVector(x: CGFloat(fp.auto_x.0), y: CGFloat(fp.auto_y.0)), forKey: ptKeys[0])
                                tone.setValue(CIVector(x: CGFloat(fp.auto_x.1), y: CGFloat(fp.auto_y.1)), forKey: ptKeys[1])
                                tone.setValue(CIVector(x: CGFloat(fp.auto_x.2), y: CGFloat(fp.auto_y.2)), forKey: ptKeys[2])
                                tone.setValue(CIVector(x: CGFloat(fp.auto_x.3), y: CGFloat(fp.auto_y.3)), forKey: ptKeys[3])
                                tone.setValue(CIVector(x: CGFloat(fp.auto_x.4), y: CGFloat(fp.auto_y.4)), forKey: ptKeys[4])
                                if let outImg = tone.outputImage {
                                    working = outImg
                                }
                            }

                            if fp.apply_color != 0, let cf = colorFilter {
                                cf.setValue(working, forKey: kCIInputImageKey)
                                cf.setValue(fp.norm_bright, forKey: kCIInputBrightnessKey)
                                cf.setValue(fp.norm_contrast, forKey: kCIInputContrastKey)
                                cf.setValue(fp.norm_sat, forKey: kCIInputSaturationKey)
                                if let outImg = cf.outputImage {
                                    working = outImg
                                }
                            }

                            if fp.apply_ir_curve != 0, let irCurve = irCurveFilter {
                                irCurve.setValue(working, forKey: kCIInputImageKey)
                                irCurve.setValue(CIVector(x: CGFloat(fp.ir_x.0), y: CGFloat(fp.ir_y.0)), forKey: ptKeys[0])
                                irCurve.setValue(CIVector(x: CGFloat(fp.ir_x.1), y: CGFloat(fp.ir_y.1)), forKey: ptKeys[1])
                                irCurve.setValue(CIVector(x: CGFloat(fp.ir_x.2), y: CGFloat(fp.ir_y.2)), forKey: ptKeys[2])
                                irCurve.setValue(CIVector(x: CGFloat(fp.ir_x.3), y: CGFloat(fp.ir_y.3)), forKey: ptKeys[3])
                                irCurve.setValue(CIVector(x: CGFloat(fp.ir_x.4), y: CGFloat(fp.ir_y.4)), forKey: ptKeys[4])
                                if let outImg = irCurve.outputImage {
                                    working = outImg
                                }
                            }

                            if fp.apply_unsharp != 0, let unsharp = unsharpFilter {
                                unsharp.setValue(working.clampedToExtent(), forKey: kCIInputImageKey)
                                unsharp.setValue(fp.unsharp_radius, forKey: kCIInputRadiusKey)
                                unsharp.setValue(fp.unsharp_intensity, forKey: kCIInputIntensityKey)
                                if let outImg = unsharp.outputImage {
                                    working = outImg.cropped(to: extent)
                                }
                            }

                            if fp.apply_sharp != 0, let sf = sharpFilter {
                                sf.setValue(working, forKey: kCIInputImageKey)
                                sf.setValue(fp.sharp_val, forKey: kCIInputSharpnessKey)
                                sf.setValue(fp.sharp_radius, forKey: kCIInputRadiusKey)
                                if let outImg = sf.outputImage {
                                    working = outImg
                                }
                            }
                            working = working.cropped(to: extent)
                        }

                        ciContext.render(working, to: dst)
                        // Giai phong tham chieu CIImage/CVPixelBuffer ngay lap tuc tren cac filter tai su dung.
                        toneFilter?.setValue(nil, forKey: kCIInputImageKey)
                        colorFilter?.setValue(nil, forKey: kCIInputImageKey)
                        irCurveFilter?.setValue(nil, forKey: kCIInputImageKey)
                        unsharpFilter?.setValue(nil, forKey: kCIInputImageKey)
                        sharpFilter?.setValue(nil, forKey: kCIInputImageKey)
                    }
                    bufferCapturer.capture(dst, timeStampNs: ts, rotation: ._0)
                } else {
                    bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
                }
            } else {
                bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
            }
        }

        pendingCont?.resume()
    }
}
