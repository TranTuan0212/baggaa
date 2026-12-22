import AVFoundation
import AudioToolbox
import CoreHaptics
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
    private let paramLock = NSLock()

    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private let motionManager = CMMotionManager()
    private var currentVideoOrientation: AVCaptureVideoOrientation = .portrait
    private var nv12Pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var irWorkspace: OpaquePointer? = lv_ir_ws_create()

    private var desiredPosition: AVCaptureDevice.Position = .back
    private var preferredFps: Int = 60    // 30 | 60 | 120 (mac dinh 60fps muot + du goc rong 4:3)
    private var currentSensorFps: Int = 60
    private var sensorFrameCounter: UInt64 = 0
    private var brightness: Int = 0       // -100..+100 (map thang vao EV phan cung cam bien iPhone)
    private var irLevel: Int = 0          // 0..100 (HDR Shadow-Lift + don sac IR)
    private var sharpness: Int = 0        // 0..100 (Natural 3-Scale Crisp Clarity NV12 C core)
    private var hardwareExposureBiasActive = false
    private var focusModeSetting: String = "auto" // auto | near | far | manual
    private var manualLensPosition: Float = 0.5   // 0.0 (gan nhat) .. 1.0 (xa nhat)
    private var minFrameIntervalSec: Double = 0.0
    private var lastFrameSentUptime: Double = 0
    private var isStandbyPaused = false
    private var isRunning = false
    private var isWarmOrHotThermal = false
    private var isCriticalThermal = false
    private var hasCapturedFirstFrame = false
    private var firstFrameContinuation: CheckedContinuation<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?

    private(set) var usingExternalCamera = false
    private(set) var activeFps: Int = 60
    private(set) var activeDimensionsText: String = "4:3"

    override init() {
        // Khong cho AVCaptureSession chiem/ghi de AVAudioSession cua LiveKit mic khi doi FPS hay doi camera (tranh cam tieng!).
        captureSession.automaticallyConfiguresApplicationAudioSession = false
        // Dat fps=60 cho WebRTC (lot gon H.264 Level 4.0 tren moi trinh duyet Web, con 120fps giu man trap cam bien 1/120s).
        let opts = BufferCaptureOptions(dimensions: Dimensions(width: 1080, height: 1440), fps: 60)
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
        stop()
        if let ws = irWorkspace {
            lv_ir_ws_destroy(ws)
            irWorkspace = nil
        }
    }

    private static func normalizeFps(_ fps: Int) -> Int {
        if fps >= 100 { return 120 }
        if fps <= 40 { return 30 }
        return 60
    }

    private static func effectiveSensorFps(preferred: Int, isCritical: Bool, isWarmOrHot: Bool) -> Int {
        if isCritical { return 15 }
        if isWarmOrHot {
            if preferred >= 120 { return 60 }
            if preferred >= 60 { return 30 }
            return 24
        }
        return preferred
    }

    func start(position: AVCaptureDevice.Position, isCritical: Bool, isWarmOrHot: Bool = false) async -> Bool {
        paramLock.lock()
        desiredPosition = position
        isCriticalThermal = isCritical
        isWarmOrHotThermal = isWarmOrHot
        minFrameIntervalSec = isCritical ? (1.0 / 16.0) : 0.0
        isStandbyPaused = false
        hasCapturedFirstFrame = false
        paramLock.unlock()

        let configured = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            sessionQueue.async { [weak self] in
                guard let self else { cont.resume(returning: false); return }
                let ok = self.configureSessionLocked(position: position, isCritical: isCritical, isWarmOrHot: isWarmOrHot)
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
        let warm = isWarmOrHotThermal
        let standby = isStandbyPaused
        paramLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            _ = self.configureSessionLocked(position: position, isCritical: critical, isWarmOrHot: warm)
            if !standby && !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    /// Chuyen nong 30 / 60 / 120 fps ngay trong luc dang phat (tu chon lai format cam bien tuong ung).
    func setTargetFps(_ fps: Int) {
        let normalized = Self.normalizeFps(fps)
        paramLock.lock()
        let changed = (preferredFps != normalized)
        preferredFps = normalized
        let active = isRunning
        let pos = desiredPosition
        let critical = isCriticalThermal
        let warm = isWarmOrHotThermal
        let standby = isStandbyPaused
        paramLock.unlock()

        guard active && changed else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            _ = self.configureSessionLocked(position: pos, isCritical: critical, isWarmOrHot: warm)
            if !standby && !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    func setBrightness(_ level: Int) {
        let clamped = max(-100, min(100, level))
        paramLock.lock()
        brightness = clamped
        paramLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let appliedHw = self.applyExposureBiasLocked(self.currentDevice, brightnessLevel: clamped)
            self.paramLock.lock()
            self.hardwareExposureBiasActive = appliedHw
            self.paramLock.unlock()
        }
    }

    private func applyExposureBiasLocked(_ device: AVCaptureDevice?, brightnessLevel: Int) -> Bool {
        guard let device, !usingExternalCamera, device.isExposureModeSupported(.continuousAutoExposure) else {
            return false
        }
        let minBias = device.minExposureTargetBias
        let maxBias = device.maxExposureTargetBias
        guard maxBias > minBias else { return false }
        let rawEv = (Float(brightnessLevel) / 100.0) * 2.0
        let clampedEv = max(minBias, min(maxBias, rawEv))
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.exposureMode = .continuousAutoExposure
            device.setExposureTargetBias(clampedEv, completionHandler: nil)
            return true
        } catch {
            return false
        }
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
            if device.isSmoothAutoFocusSupported {
                // Bat net nhanh tuc thi thay vi keo net cham kieu quay phim.
                device.isSmoothAutoFocusEnabled = false
            }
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

    func applyThermalMode(isCritical: Bool, isWarmOrHot: Bool = false) {
        paramLock.lock()
        isCriticalThermal = isCritical
        isWarmOrHotThermal = isWarmOrHot
        let pref = preferredFps
        let effFps = Self.effectiveSensorFps(preferred: pref, isCritical: isCritical, isWarmOrHot: isWarmOrHot)
        minFrameIntervalSec = isCritical ? (1.0 / 16.0) : (isWarmOrHot ? (1.0 / Double(effFps + 2)) : 0.0)
        let active = isRunning
        paramLock.unlock()

        guard active else { return }
        sessionQueue.async { [weak self] in
            guard let self, let dev = self.currentDevice else { return }
            self.applyDeviceFpsLocked(dev, targetFps: effFps)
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

    private func configureSessionLocked(position: AVCaptureDevice.Position, isCritical: Bool, isWarmOrHot: Bool = false) -> Bool {
        let (device, isExt) = discoverCamera(position: position)
        guard let device else { return false }
        usingExternalCamera = isExt

        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }
        // Tat Wide Color P3 de khop truc tiep .sRGB (giong SloMoLive -> mat may, khong lech mau).
        captureSession.automaticallyConfiguresCaptureDeviceForWideColor = false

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
            // Dung dinh dang goc 420v SDR 8-bit giong SloMoLive -> VideoToolbox HW encode truc tiep khong doi he mau.
            out.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            ]
            out.setSampleBufferDelegate(self, queue: outputQueue)
            guard captureSession.canAddOutput(out) else { return false }
            captureSession.addOutput(out)
            videoOutput = out
        }

        paramLock.lock()
        let prefFps = preferredFps
        paramLock.unlock()
        let targetFps = Self.effectiveSensorFps(preferred: prefFps, isCritical: isCritical, isWarmOrHot: isWarmOrHot)

        // Chon dung format goc 8-bit 420v SDR (1280x720 / 1440x1080 / 1920x1080) -> Zero-Copy thang vao VideoToolbox, KHONG downscale CPU.
        if let bestFmt = selectBestFullFovHighFpsFormat(for: device, wantFps: Double(prefFps)) {
            captureSession.sessionPreset = .inputPriority
            do {
                try device.lockForConfiguration()
                device.activeFormat = bestFmt
                device.videoZoomFactor = 1.0
                if bestFmt.supportedColorSpaces.contains(.sRGB) {
                    device.activeColorSpace = .sRGB
                }
                // Tat Video HDR (giong SloMoLive) de tranh chup ghep da phoi sang gay bong mo kep khi cu dong.
                if device.automaticallyAdjustsVideoHDREnabled {
                    device.automaticallyAdjustsVideoHDREnabled = false
                }
                if device.isVideoHDREnabled {
                    device.isVideoHDREnabled = false
                }
                // Tat Low Light Boost de iOS khong tu tut FPS hay keo dai man trap trong phong toi.
                if device.isLowLightBoostSupported {
                    device.automaticallyEnablesLowLightBoostWhenAvailable = false
                }
                // Tat sua meo hinh hoc de ISP khong warp lai tung frame (giam nhiet + giu do sac net goc).
                if device.isGeometricDistortionCorrectionSupported {
                    device.isGeometricDistortionCorrectionEnabled = false
                }
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = false
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                if let (duration, applied) = bestFrameDuration(for: bestFmt, desiredFps: Double(targetFps)) {
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                    activeFps = applied
                    paramLock.lock()
                    currentSensorFps = applied
                    paramLock.unlock()
                }
                let d = CMVideoFormatDescriptionGetDimensions(bestFmt.formatDescription)
                activeDimensionsText = "\(d.height)×\(d.width)"
                device.unlockForConfiguration()
                // Khoa can bang trang sau 0.8s de ISP khong tinh lai AWB 60-120 lan/giay khi live (giong SloMoLive).
                sessionQueue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let self, let dev = self.currentDevice,
                          self.isRunning,
                          dev.isWhiteBalanceModeSupported(.locked),
                          dev.whiteBalanceMode != .locked else { return }
                    do {
                        try dev.lockForConfiguration()
                        dev.whiteBalanceMode = .locked
                        dev.unlockForConfiguration()
                    } catch {}
                }
            } catch {
                activeFps = targetFps
                paramLock.lock()
                currentSensorFps = targetFps
                paramLock.unlock()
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
        let curBright = brightness
        paramLock.unlock()
        applyFocusLocked(device, mode: curFocusMode, lensPos: curLensPos)
        let appliedHwEv = applyExposureBiasLocked(device, brightnessLevel: curBright)
        paramLock.lock()
        hardwareExposureBiasActive = appliedHwEv
        paramLock.unlock()

        return true
    }

    private func startMotionOrientationTracking() {
        guard motionManager.isAccelerometerAvailable, !motionManager.isAccelerometerActive else { return }
        motionManager.accelerometerUpdateInterval = 0.5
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

    /// Chon format NV12 8-bit goc phan cung theo chuan SloMoLive (420v SDR + .sRGB + uu tien Binned mat may & it nhieu).
    /// - 60fps / 120fps: uu tien dung 1280x720 goc (Zero-Copy, KHONG downscale CPU, lot chuan H.264 Level 4.0 tren Web).
    /// - 30fps: uu tien 1440x1080 (4:3 goc rong) hoac 1280x720.
    private func selectBestFullFovHighFpsFormat(for device: AVCaptureDevice, wantFps: Double) -> AVCaptureDevice.Format? {
        let candidates: [(AVCaptureDevice.Format, Int, Int, Double, Bool, Bool)] = device.formats.compactMap { fmt in
            let subType = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
            let is420v = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let is420f = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            guard is420v || is420f else { return nil }

            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let w = Int(dims.width)
            let h = Int(dims.height)
            guard w >= 640, h >= 480, w <= 1920, h <= 1440 else { return nil }

            let maxRate = fmt.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            guard maxRate >= 29.5 else { return nil }

            return (fmt, w, h, maxRate, is420v, abs((Double(w) / Double(h)) - (4.0 / 3.0)) < 0.06)
        }
        guard !candidates.isEmpty else { return nil }

        let want120 = wantFps >= 115.0
        let want60 = wantFps >= 55.0 && !want120
        var bestFormat: AVCaptureDevice.Format?
        var bestScore = Int.min

        for (fmt, w, h, maxRate, is420v, isFourThree) in candidates {
            let maxDim = max(w, h)
            let minDim = min(w, h)
            var score = 0

            if want120 {
                if maxRate >= 119.0 { score += 500_000 }
                else if maxRate >= 59.0 { score += 200_000 }
                else { score += 10_000 }
                if maxDim == 1280 && minDim == 720 { score += 120_000 }
                else if maxDim == 1920 && minDim == 1080 { score += 50_000 }
            } else if want60 {
                if maxRate >= 59.0 { score += 400_000 }
                else { score += 10_000 }
                if maxDim == 1280 && minDim == 720 { score += 120_000 }
                else if maxDim == 1280 && minDim == 960 { score += 110_000 }
                else if maxDim == 1440 && minDim == 1080 { score += 80_000 }
                else if maxDim == 1920 && minDim == 1080 { score += 70_000 }
            } else {
                score += 200_000
                if isFourThree { score += 80_000 }
                if maxDim == 1440 && minDim == 1080 { score += 60_000 }
                else if maxDim == 1280 && minDim == 720 { score += 50_000 }
                else if maxDim == 1920 && minDim == 1080 { score += 45_000 }
            }

            // Chuan SloMoLive: uu tien Binned (gop 2x2 phan cung tren cam bien -> sang hon, it nhieu, mat may) + 420v + sRGB.
            if fmt.isVideoBinned { score += 15_000 }
            if is420v { score += 8_000 }
            if fmt.supportedColorSpaces.contains(.sRGB) { score += 6_000 }
            score += Int(fmt.videoFieldOfView * 100)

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
              let (duration, applied) = bestFrameDuration(for: device.activeFormat, desiredFps: Double(max(15, min(120, targetFps)))) else {
            return
        }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
            activeFps = applied
            paramLock.lock()
            currentSensorFps = applied
            paramLock.unlock()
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

    private func ensureNv12Pool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pool = nv12Pool, poolWidth == width, poolHeight == height {
            return pool
        }
        var pool: CVPixelBufferPool?
        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pixelAttrs as CFDictionary, &pool)
        nv12Pool = pool
        poolWidth = width
        poolHeight = height
        return pool
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate (outputQueue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let srcBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let w = CVPixelBufferGetWidth(srcBuffer)
        let h = CVPixelBufferGetHeight(srcBuffer)
        paramLock.lock()
        let paused = isStandbyPaused || !isRunning
        let minInterval = minFrameIntervalSec
        let curBrightness = brightness
        let curIr = irLevel
        let curSharpness = sharpness
        let useHwEv = hardwareExposureBiasActive
        let sensorFps = currentSensorFps
        // O che do 120fps: dung bo dem chan/le (lay 1 bo 1) de ra dung 60.00fps deu nhip (khong judder) ma van giu man trap 1/120s!
        sensorFrameCounter &+= 1
        let dropFor120To60 = (sensorFps > 65) && ((sensorFrameCounter & 1) == 1)
        let shouldDrop = paused || dropFor120To60 || (minInterval > 0 && (now - lastFrameSentUptime < minInterval))
        if !shouldDrop {
            lastFrameSentUptime = now
            hasCapturedFirstFrame = true
        }
        let pendingCont = (!shouldDrop) ? firstFrameContinuation : nil
        if pendingCont != nil { firstFrameContinuation = nil }
        paramLock.unlock()

        if shouldDrop { return }

        let ts = VideoCapturer.createTimeStampNs()
        let swBrightness = useHwEv ? 0 : curBrightness

        // Zero-Copy goc giong SloMoLive: KHONG downscale bilinear CPU khi o 60/120fps (chi xu ly khi co bo loc/do net).
        let outW = w
        let outH = h
        if swBrightness == 0 && curIr == 0 && curSharpness == 0 {
            // Fast path zero-copy: day thang NV12 420v tu cam bien vao VideoToolbox HW (0% CPU, sac net 100%!).
            bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
        } else if CVPixelBufferIsPlanar(srcBuffer),
                  CVPixelBufferGetPlaneCount(srcBuffer) >= 2,
                  let ws = irWorkspace {
            if let pool = ensureNv12Pool(width: outW, height: outH) {
                var outPb: CVPixelBuffer?
                if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outPb) == kCVReturnSuccess,
                   let dst = outPb {
                    CVBufferPropagateAttachments(srcBuffer, dst)
                    CVPixelBufferLockBaseAddress(srcBuffer, .readOnly)
                    CVPixelBufferLockBaseAddress(dst, [])
                    if let srcY = CVPixelBufferGetBaseAddressOfPlane(srcBuffer, 0),
                       let srcUV = CVPixelBufferGetBaseAddressOfPlane(srcBuffer, 1),
                       let dstY = CVPixelBufferGetBaseAddressOfPlane(dst, 0),
                       let dstUV = CVPixelBufferGetBaseAddressOfPlane(dst, 1) {
                        lv_ir_process_nv12_scaled(
                            ws,
                            srcY.assumingMemoryBound(to: UInt8.self),
                            Int32(CVPixelBufferGetBytesPerRowOfPlane(srcBuffer, 0)),
                            srcUV.assumingMemoryBound(to: UInt8.self),
                            Int32(CVPixelBufferGetBytesPerRowOfPlane(srcBuffer, 1)),
                            Int32(w),
                            Int32(h),
                            dstY.assumingMemoryBound(to: UInt8.self),
                            Int32(CVPixelBufferGetBytesPerRowOfPlane(dst, 0)),
                            dstUV.assumingMemoryBound(to: UInt8.self),
                            Int32(CVPixelBufferGetBytesPerRowOfPlane(dst, 1)),
                            Int32(outW),
                            Int32(outH),
                            Int32(swBrightness),
                            Int32(curIr),
                            Int32(curSharpness)
                        )
                    }
                    CVPixelBufferUnlockBaseAddress(dst, [])
                    CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly)
                    bufferCapturer.capture(dst, timeStampNs: ts, rotation: ._0)
                } else {
                    bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
                }
            } else {
                bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
            }
        } else {
            bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
        }

        pendingCont?.resume()
    }
}
