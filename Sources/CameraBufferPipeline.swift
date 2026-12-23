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

    private var desiredPosition: AVCaptureDevice.Position = .back
    private var preferredFps: Int = 30    // 30 | 60 | 120 (mac dinh 30fps mat may + man trap nhanh 1/200s chong nhoe)
    private var currentSensorFps: Int = 30
    private var sensorFrameCounter: UInt64 = 0
    private var brightness: Int = 0       // -100..+100 (map thang vao EV phan cung cam bien iPhone, 0% CPU)
    private var irLevel: Int = 0          // 0..100 (thuat toan goc v2.3.27: balanced IR S-curve + don sac NV12)
    private var sharpness: Int = 0        // 0..100 (thuat toan goc v2.3.27: 2-scale Local IR Clarity SoftSign)
    private var irWorkspace: OpaquePointer? = lv_ir_ws_create()
    private var nv12Pool: CVPixelBufferPool?
    private var nv12PoolWidth: Int = 0
    private var nv12PoolHeight: Int = 0
    private var nv12PoolFmt: OSType = 0
    private var focusModeSetting: String = "near" // near (0ms hyperfocal mac dinh) | auto | far | manual | lock
    private var manualLensPosition: Float = 0.72  // 0.0 (gan nhat) .. 1.0 (xa nhat); 0.72 = vung net sau ~40cm-2m (0ms)
    private var focusPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
    private var lockedBaseIso: Float = 0
    private var lockedBaseBrightness: Int = 0
    private var fastAeIso: Float = 0
    private var fastAeDurSec: Double = 0
    private var lastBrightObjectUptime: Double = 0
    private var isFastAeUpdating: Bool = false
    private var minFrameIntervalSec: Double = 0.0
    private var lastFrameSentUptime: Double = 0
    private var isStandbyPaused = false
    private var isRunning = false
    private var isFairThermal = false
    private var isWarmOrHotThermal = false
    private var isCriticalThermal = false
    private var hasCapturedFirstFrame = false
    private var firstFrameContinuation: CheckedContinuation<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?

    private(set) var usingExternalCamera = false
    private(set) var activeFps: Int = 30
    private(set) var activeDimensionsText: String = "16:9"

    init(initialFps: Int = 30) {
        let norm = Self.normalizeFps(initialFps)
        let outFps = (norm <= 30) ? 30 : 60
        self.preferredFps = norm
        self.currentSensorFps = norm
        self.activeFps = norm
        if let savedLens = UserDefaults.standard.object(forKey: "lv_ios_manual_lens_pos") as? NSNumber {
            self.manualLensPosition = max(0.0, min(1.0, savedLens.floatValue))
        }
        // Khong cho AVCaptureSession chiem/ghi de AVAudioSession cua LiveKit mic khi doi FPS hay doi camera (tranh cam tieng!).
        captureSession.automaticallyConfiguresApplicationAudioSession = false
        // Dat dung fps dau ra (30 hoac 60) khop 1:1 voi VideoToolbox ExpectedFrameRate de KHONG bi bop bitrate xuong 41k/5fps.
        let opts = BufferCaptureOptions(dimensions: Dimensions(width: 1280, height: 720), fps: outFps)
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
        if let ws = irWorkspace {
            lv_ir_ws_destroy(ws)
            irWorkspace = nil
        }
        if motionManager.isAccelerometerActive {
            motionManager.stopAccelerometerUpdates()
        }
        // Tuyet doi KHONG goi stop() hay tao [weak self] trong deinit (gay crash EXC_BREAKPOINT tren Swift runtime).
        let session = captureSession
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private static func normalizeFps(_ fps: Int) -> Int {
        if fps >= 100 { return 120 }
        if fps <= 40 { return 30 }
        return 60
    }

    private static func effectiveSensorFps(preferred: Int, isCritical: Bool, isWarmOrHot: Bool, isFair: Bool = false) -> Int {
        if isCritical { return 15 }
        if isWarmOrHot { return 24 }
        // Ha nhiet som ngay khi may chom am (.fair): 120 -> 60, 60 -> 30 de than may khong bao gio nong rat.
        if isFair {
            if preferred >= 120 { return 60 }
            if preferred >= 60 { return 30 }
            return 30
        }
        return preferred
    }

    func start(position: AVCaptureDevice.Position, isCritical: Bool, isWarmOrHot: Bool = false, isFair: Bool = false) async -> Bool {
        paramLock.lock()
        desiredPosition = position
        isCriticalThermal = isCritical
        isWarmOrHotThermal = isWarmOrHot
        isFairThermal = isFair
        minFrameIntervalSec = isCritical ? (1.0 / 16.0) : 0.0
        isStandbyPaused = false
        hasCapturedFirstFrame = false
        paramLock.unlock()

        let configured = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            sessionQueue.async { [weak self] in
                guard let self else { cont.resume(returning: false); return }
                let ok = self.configureSessionLocked(position: position, isCritical: isCritical, isWarmOrHot: isWarmOrHot, isFair: isFair)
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
        let fair = isFairThermal
        let standby = isStandbyPaused
        paramLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            _ = self.configureSessionLocked(position: position, isCritical: critical, isWarmOrHot: warm, isFair: fair)
            if !standby && !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    /// Chuyen nong 30 / 60 / 120 fps ngay trong luc dang phat.
    /// Giua 30 <-> 60 fps: giu nguyen format 1280x720 va chi doi frame duration tai cho (khong thao/gan lai camera, khong giat khung).
    func setTargetFps(_ fps: Int) {
        let normalized = Self.normalizeFps(fps)
        paramLock.lock()
        let prevFps = preferredFps
        let changed = (prevFps != normalized)
        preferredFps = normalized
        let active = isRunning
        let pos = desiredPosition
        let critical = isCriticalThermal
        let warm = isWarmOrHotThermal
        let fair = isFairThermal
        let standby = isStandbyPaused
        let effFps = Self.effectiveSensorFps(preferred: normalized, isCritical: critical, isWarmOrHot: warm, isFair: fair)
        paramLock.unlock()

        guard active && changed else { return }
        let needsFormatSwitch = (prevFps >= 115) != (normalized >= 115)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !needsFormatSwitch,
               let dev = self.currentDevice,
               let (_, applied) = self.bestFrameDuration(for: dev.activeFormat, desiredFps: Double(effFps)),
               applied >= effFps - 2 {
                self.applyDeviceFpsLocked(dev, targetFps: effFps)
            } else {
                _ = self.configureSessionLocked(position: pos, isCritical: critical, isWarmOrHot: warm, isFair: fair)
            }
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
            _ = self.applyExposureBiasLocked(self.currentDevice, brightnessLevel: clamped)
        }
    }

    private func applyExposureBiasLocked(_ device: AVCaptureDevice?, brightnessLevel: Int) -> Bool {
        guard let device, !usingExternalCamera else { return false }
        paramLock.lock()
        let isLocked = (focusModeSetting == "lock")
        let baseIso = lockedBaseIso
        let baseBright = lockedBaseBrightness
        paramLock.unlock()

        // Khi dang Khoa Net + Phoi sang (AE Lock): tinh chinh ISO thu cong quanh muc da khoa ma KHONG mo khoa AE!
        if isLocked && baseIso > 0 && device.isExposureModeSupported(.custom) {
            let deltaEv = Float(brightnessLevel - baseBright) / 100.0 * 1.5
            let scaledIso = baseIso * pow(2.0, deltaEv)
            let minIso = device.activeFormat.minISO
            let maxIso = device.activeFormat.maxISO
            let clampedIso = max(minIso, min(maxIso, scaledIso))
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration, iso: clampedIso, completionHandler: nil)
                return true
            } catch {
                return false
            }
        }

        // Khi dang dung Fast Highlight-Guard AE (.custom): cho phep phan hoi thanh Do sang NGAY o frame tiep theo (khong giat ve Apple AE cham).
        if !isLocked && device.isExposureModeSupported(.custom) {
            lastBrightObjectUptime = 0
            return true
        }

        guard device.isExposureModeSupported(.continuousAutoExposure) else {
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
            if device.exposureMode != .continuousAutoExposure {
                device.exposureMode = .continuousAutoExposure
            }
            device.setExposureTargetBias(clampedEv, completionHandler: nil)
            return true
        } catch {
            return false
        }
    }

    func setIrLevel(_ level: Int) {
        let clamped = max(0, min(100, level))
        paramLock.lock()
        irLevel = clamped
        paramLock.unlock()
    }

    func setSharpness(_ level: Int) {
        let clamped = max(0, min(100, level))
        paramLock.lock()
        sharpness = clamped
        paramLock.unlock()
    }

    func setFocus(mode: String, positionPercent: Int? = nil, x: Double? = nil, y: Double? = nil) {
        let normalizedMode: String
        switch mode {
        case "near", "far", "manual", "lock": normalizedMode = mode
        default: normalizedMode = "auto"
        }
        let isExplicitTap = (x != nil && y != nil)
        paramLock.lock()
        focusModeSetting = normalizedMode
        if let pct = positionPercent {
            let clampedPos = Float(max(0, min(100, pct))) / 100.0
            manualLensPosition = clampedPos
            if normalizedMode == "manual" {
                UserDefaults.standard.set(clampedPos, forKey: "lv_ios_manual_lens_pos")
            }
        }
        if let fx = x, let fy = y {
            focusPoint = CGPoint(x: max(0.05, min(0.95, fx)), y: max(0.05, min(0.95, fy)))
        } else if normalizedMode != "manual" && normalizedMode != "lock" {
            focusPoint = CGPoint(x: 0.5, y: 0.5)
        }
        let targetMode = focusModeSetting
        let targetPos = manualLensPosition
        let targetPoint = focusPoint
        paramLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.applyFocusLocked(self.currentDevice, mode: targetMode, lensPos: targetPos, point: targetPoint, explicitTap: isExplicitTap)
        }
    }

    private func applyFocusLocked(_ device: AVCaptureDevice?, mode: String, lensPos: Float, point: CGPoint = CGPoint(x: 0.5, y: 0.5), explicitTap: Bool = false) {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            if device.isSmoothAutoFocusSupported {
                // Bat net nhanh tuc thi thay vi keo net cham kieu quay phim.
                device.isSmoothAutoFocusEnabled = false
            }
            if mode == "lock" {
                // Khoa cung CA Tieu cu (AF Lock) LAN Phoi sang (AE Lock) tai dung muc dang ro -> 0ms tre!
                device.isSubjectAreaChangeMonitoringEnabled = false
                if device.isLockingFocusWithCustomLensPositionSupported {
                    device.setFocusModeLocked(lensPosition: AVCaptureDevice.currentLensPosition, completionHandler: nil)
                } else if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
                if device.isExposureModeSupported(.locked) {
                    let curIso = device.iso
                    paramLock.lock()
                    lockedBaseIso = curIso
                    lockedBaseBrightness = brightness
                    paramLock.unlock()
                    device.exposureMode = .locked
                }
                device.unlockForConfiguration()
                return
            }
            if mode == "near" {
                // Vung net sau co dinh 0ms (Hyperfocal 0.72 = ~40cm -> >2m tren cam truoc 23mm 14 Pro Max; neu da chinh Tay truoc do thi uu tien dung muc luu san).
                device.isSubjectAreaChangeMonitoringEnabled = false
                if device.isLockingFocusWithCustomLensPositionSupported {
                    let nearLens = max(0.0, min(1.0, lensPos))
                    device.setFocusModeLocked(lensPosition: nearLens, completionHandler: nil)
                } else if device.isAutoFocusRangeRestrictionSupported {
                    device.autoFocusRangeRestriction = .near
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
                device.unlockForConfiguration()
                return
            }
            if mode == "manual" {
                device.isSubjectAreaChangeMonitoringEnabled = false
                if device.isLockingFocusWithCustomLensPositionSupported {
                    let clamped = max(0.0, min(1.0, lensPos))
                    device.setFocusModeLocked(lensPosition: clamped, completionHandler: nil)
                }
                device.unlockForConfiguration()
                return
            }
            // Che do Auto / Xa: dung .continuousAutoFocus thuan (KHONG dong bang 0.35s bang .autoFocus tru khi cham truc tiep len video).
            device.isSubjectAreaChangeMonitoringEnabled = false
            if device.isAutoFocusRangeRestrictionSupported {
                device.autoFocusRangeRestriction = (mode == "far") ? .far : .none
            }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = point
            }
            if explicitTap && device.isFocusModeSupported(.autoFocus) {
                device.focusMode = .autoFocus
                device.unlockForConfiguration()
                sessionQueue.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                    guard let self, let dev = self.currentDevice, dev === device else { return }
                    self.paramLock.lock()
                    let stillAuto = self.isRunning && !self.isStandbyPaused && (self.focusModeSetting == "auto" || self.focusModeSetting == "far")
                    self.paramLock.unlock()
                    guard stillAuto, dev.isFocusModeSupported(.continuousAutoFocus) else { return }
                    do {
                        try dev.lockForConfiguration()
                        dev.focusMode = .continuousAutoFocus
                        dev.unlockForConfiguration()
                    } catch {}
                }
                return
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            } else if device.isFocusModeSupported(.autoFocus) {
                device.focusMode = .autoFocus
            }
            device.unlockForConfiguration()
        } catch {}
    }

    /// Do nhanh muc sang p98 TOAN KHUNG (10%..90%, 192 diem, 0.02ms CPU): bat trung vat trang IR o bat ky goc nao (trai/phai/tren/duoi/giua).
    private static func measureCenterP95(srcY: UnsafePointer<UInt8>, stride: Int, width: Int, height: Int) -> Int {
        guard width >= 32, height >= 32 else { return 128 }
        let x0 = width / 10
        let y0 = height / 10
        let spanX = max(16, (width * 8) / 10)
        let spanY = max(12, (height * 8) / 10)
        var hist = [Int](repeating: 0, count: 256)
        var count = 0
        for gy in 0..<12 {
            let py = y0 + (gy * spanY) / 12
            let row = srcY + py * stride
            for gx in 0..<16 {
                let px = x0 + (gx * spanX) / 16
                hist[Int(row[px])] += 1
                count += 1
            }
        }
        let targetRank = max(1, (count * 98) / 100)
        var acc = 0
        for v in 0..<256 {
            acc += hist[v]
            if acc >= targetRank { return v }
        }
        return 128
    }

    /// Phoi sang chong choi sieu toc 30-60ms (nhanh gap 10x Apple AE, giu man trap <= 1/120s, khoa tran ISO nen toi & giu 0.65s):
    /// vat trang IR luot nhanh qua la ro ngay tuc thi ma KHONG can bam nut Khoa!
    private func stepFastHighlightGuardAE(p95: Int, now: Double, brightnessLevel: Int) {
        paramLock.lock()
        if isFastAeUpdating || !isRunning || isStandbyPaused || focusModeSetting == "lock" {
            paramLock.unlock()
            return
        }
        isFastAeUpdating = true
        paramLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.paramLock.lock()
                self.isFastAeUpdating = false
                self.paramLock.unlock()
            }
            guard let dev = self.currentDevice, !self.usingExternalCamera, dev.isExposureModeSupported(.custom) else {
                return
            }

            let fmt = dev.activeFormat
            let minIso = fmt.minISO
            let maxIso = fmt.maxISO
            guard maxIso > minIso else { return }

            let minDur = fmt.minExposureDuration
            let fmtMaxDur = fmt.maxExposureDuration
            let frameMaxDur = dev.activeVideoMaxFrameDuration.isValid ? dev.activeVideoMaxFrameDuration : fmtMaxDur
            let hardMaxDur = (CMTimeCompare(fmtMaxDur, frameMaxDur) < 0) ? fmtMaxDur : frameMaxDur
            let minDurSec = max(0.00002, CMTimeGetSeconds(minDur))
            let hardMaxDurSec = max(minDurSec, CMTimeGetSeconds(hardMaxDur))

            // Man trap toi da 1/120s (8.33ms) de dong bang chuyen dong nhanh; cho phep toi 1/60s neu nguoi dung keo Do sang > +40.
            let prefDurCapSec = (brightnessLevel > 40) ? (1.0 / 60.0) : (1.0 / 120.0)
            let maxAllowedDurSec = max(minDurSec, min(hardMaxDurSec, prefDurCapSec))

            // Gioi han tran ISO nen toi (~480, tang toi da ~1400 khi keo Do sang duong) -> khong bao gio vot ISO 2500 gay choi trang!
            let brightBoost = max(0, brightnessLevel)
            let baseCapIso: Float = 480.0 + Float(brightBoost) * 9.2
            let darkIsoCap = max(minIso, min(maxIso, max(minIso * 6.0, baseCapIso)))

            // Muc sang muc tieu cho vung trang IR toan khung (170 +- 36 theo thanh Do sang -> dat long dia vao dung vung S-curve sac net nhat).
            let targetP95 = max(105.0, min(215.0, 170.0 + Double(brightnessLevel) * 0.36))

            var curIso = self.fastAeIso > 0 ? self.fastAeIso : max(minIso, min(darkIsoCap, dev.iso))
            var curDurSec = self.fastAeDurSec > 0 ? self.fastAeDurSec : max(minDurSec, min(maxAllowedDurSec, CMTimeGetSeconds(dev.exposureDuration)))
            curIso = max(minIso, min(maxIso, curIso))
            curDurSec = max(minDurSec, min(maxAllowedDurSec, curDurSec))

            var nextIso = curIso
            var nextDurSec = curDurSec

            if Double(p95) > targetP95 + 7.0 {
                // Vat trang vua luot vao -> ha sang CUC NHANH trong 1-2 frame (30-60ms)!
                self.lastBrightObjectUptime = now
                let dropMul: Double = (p95 >= 230) ? 0.56 : max(0.62, pow(targetP95 / Double(p95), 0.90))
                let rawIso = curIso * Float(dropMul)
                if rawIso < minIso {
                    nextIso = minIso
                    nextDurSec = max(minDurSec, curDurSec * Double(rawIso / minIso))
                } else {
                    nextIso = rawIso
                }
            } else if Double(p95) < targetP95 - 12.0 {
                // Nen toi: GIU nguyen muc sang 0.65s sau khi vat vua luot qua -> dua qua dua lai 0ms KHONG bi choi!
                if now - self.lastBrightObjectUptime >= 0.65 {
                    let liftMul = min(1.14, pow(targetP95 / max(Double(p95), 24.0), 0.35))
                    if curDurSec < maxAllowedDurSec * 0.96 {
                        let rawDur = curDurSec * liftMul
                        if rawDur > maxAllowedDurSec {
                            nextDurSec = maxAllowedDurSec
                            nextIso = min(darkIsoCap, curIso * Float(rawDur / maxAllowedDurSec))
                        } else {
                            nextDurSec = rawDur
                        }
                    } else {
                        nextIso = min(darkIsoCap, curIso * Float(liftMul))
                    }
                }
            }

            // Giu ISO trong tran darkIsoCap neu dang vuot qua (vd luc moi khoi dong).
            if nextIso > darkIsoCap {
                nextIso = darkIsoCap
            }
            nextIso = max(minIso, min(maxIso, nextIso))
            nextDurSec = max(minDurSec, min(maxAllowedDurSec, nextDurSec))

            let isoDiff = abs(nextIso - curIso) / max(curIso, 1.0)
            let durDiff = abs(nextDurSec - curDurSec) / max(curDurSec, 0.0001)
            let needInit = (dev.exposureMode != .custom) || (self.fastAeIso <= 0)
            guard needInit || isoDiff > 0.035 || durDiff > 0.04 else { return }

            var targetDur = CMTimeMakeWithSeconds(nextDurSec, preferredTimescale: 1_000_000)
            if CMTimeCompare(targetDur, minDur) < 0 { targetDur = minDur }
            if CMTimeCompare(targetDur, hardMaxDur) > 0 { targetDur = hardMaxDur }

            do {
                try dev.lockForConfiguration()
                dev.setExposureModeCustom(duration: targetDur, iso: nextIso, completionHandler: nil)
                dev.unlockForConfiguration()
                self.fastAeIso = nextIso
                self.fastAeDurSec = CMTimeGetSeconds(targetDur)
            } catch {}
        }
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

    func applyThermalMode(isCritical: Bool, isWarmOrHot: Bool = false, isFair: Bool = false) {
        paramLock.lock()
        isCriticalThermal = isCritical
        isWarmOrHotThermal = isWarmOrHot
        isFairThermal = isFair
        let pref = preferredFps
        let effFps = Self.effectiveSensorFps(preferred: pref, isCritical: isCritical, isWarmOrHot: isWarmOrHot, isFair: isFair)
        minFrameIntervalSec = isCritical ? (1.0 / 16.0) : (isWarmOrHot ? (1.0 / 25.0) : 0.0)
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
            Self.tearDownCaptureSession(session)
            self?.currentInput = nil
            self?.videoOutput = nil
            self?.currentDevice = nil
        }
    }

    /// Dung han AVCaptureSession va cho giai phong phan cung xong 100% truoc khi unpublish / tao pipeline moi.
    func stopAndWait() async {
        paramLock.lock()
        isRunning = false
        isStandbyPaused = false
        let cont = firstFrameContinuation
        firstFrameContinuation = nil
        paramLock.unlock()
        cont?.resume()
        stopMotionOrientationTracking()

        let session = captureSession
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [weak self] in
                Self.tearDownCaptureSession(session)
                self?.currentInput = nil
                self?.videoOutput = nil
                self?.currentDevice = nil
                done.resume()
            }
        }
    }

    private static func tearDownCaptureSession(_ session: AVCaptureSession) {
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

    private func configureSessionLocked(position: AVCaptureDevice.Position, isCritical: Bool, isWarmOrHot: Bool = false, isFair: Bool = false) -> Bool {
        let (device, isExt) = discoverCamera(position: position)
        guard let device else { return false }
        usingExternalCamera = isExt
        fastAeIso = 0
        fastAeDurSec = 0
        lastBrightObjectUptime = 0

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
        let targetFps = Self.effectiveSensorFps(preferred: prefFps, isCritical: isCritical, isWarmOrHot: isWarmOrHot, isFair: isFair)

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
                    setDeviceFrameDurationLocked(device, duration: duration)
                    activeFps = applied
                    paramLock.lock()
                    currentSensorFps = applied
                    paramLock.unlock()
                    // Khoa tran man trap tu dong <= 1/100s (10ms) trong che do Auto: thu sang gap doi 1/200s (tranh ISP khu nhieu lam bet chi tiet mo) ma van nhanh gap 3.3x 1/30s chong nhoe chuyen dong!
                    let fastTarget = CMTime(value: 1, timescale: 100)
                    let minExp = bestFmt.minExposureDuration
                    let maxExp = bestFmt.maxExposureDuration
                    var capExp = fastTarget
                    if CMTimeCompare(capExp, minExp) < 0 { capExp = minExp }
                    if CMTimeCompare(capExp, maxExp) > 0 { capExp = maxExp }
                    if CMTimeCompare(capExp, duration) > 0 { capExp = duration }
                    device.activeMaxExposureDuration = capExp
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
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
        // Tu dong tat gia toc ke sau 2.5s khi da khoa dung chieu ngang/doc (giong SloMoLive -> giam nhiet/pin trong luc live).
        sessionQueue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self else { return }
            self.paramLock.lock()
            let stillLive = self.isRunning && !self.isStandbyPaused
            self.paramLock.unlock()
            if stillLive {
                self.stopMotionOrientationTracking()
            }
        }

        paramLock.lock()
        let curFocusMode = focusModeSetting
        let curLensPos = manualLensPosition
        let curBright = brightness
        paramLock.unlock()
        applyFocusLocked(device, mode: curFocusMode, lensPos: curLensPos)
        _ = applyExposureBiasLocked(device, brightnessLevel: curBright)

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

    /// Chon format NV12 8-bit dong nhat 1280x720 (420v SDR + .sRGB + Binned) cho ca 30 / 60 / 120fps:
    /// - Loai bo 1440x1080 (gay sut ve 23k-88k / 0-5fps khi truyen qua TCP voi ca ngang lan doc).
    /// - 30fps va 60fps dung chung dung 1 format 1280x720 -> chuyen nong tuc thi, khong thao/gan lai input.
    private func selectBestFullFovHighFpsFormat(for device: AVCaptureDevice, wantFps: Double) -> AVCaptureDevice.Format? {
        let candidates: [(AVCaptureDevice.Format, Int, Int, Double, Bool, Bool)] = device.formats.compactMap { fmt in
            let subType = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
            let is420v = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let is420f = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            guard is420v || is420f else { return nil }

            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let w = Int(dims.width)
            let h = Int(dims.height)
            let maxDim = max(w, h)
            let minDim = min(w, h)
            guard w >= 640, h >= 480, maxDim <= 1920, minDim <= 1080 else { return nil }
            // Bo 1440x1080 (1.55M px): qua nang khi di qua TCP fallback.
            if maxDim == 1440 && minDim == 1080 { return nil }

            let maxRate = fmt.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            guard maxRate >= 29.5 else { return nil }

            return (fmt, w, h, maxRate, is420v, abs((Double(w) / Double(h)) - (4.0 / 3.0)) < 0.06)
        }
        guard !candidates.isEmpty else { return nil }

        let want120 = wantFps >= 115.0
        let poolForFov: [(AVCaptureDevice.Format, Int, Int, Double, Bool, Bool)] = {
            if want120 {
                let p120 = candidates.filter { $0.3 >= 119.0 }
                if !p120.isEmpty { return p120 }
            }
            let p60 = candidates.filter { $0.3 >= 59.0 }
            return p60.isEmpty ? candidates : p60
        }()
        let maxFov = poolForFov.map { $0.0.videoFieldOfView }.max() ?? 0
        let idealArea = 1280 * 720

        var bestFormat: AVCaptureDevice.Format?
        var bestScore = Int.min

        for (fmt, w, h, maxRate, is420v, _) in candidates {
            let maxDim = max(w, h)
            let minDim = min(w, h)
            var score = 0

            if want120 {
                if maxRate >= 119.0 { score += 500_000 }
                else if maxRate >= 59.0 { score += 200_000 }
                else { score += 10_000 }
            } else {
                // Ca 30fps va 60fps deu uu tien format ho tro >= 60fps de dung chung dung 1280x720 on dinh.
                if maxRate >= 59.0 { score += 400_000 }
                else { score += 10_000 }
            }

            if maxDim == 1280 && minDim == 720 { score += 160_000 }
            else if maxDim == 1280 && minDim == 960 { score += 80_000 }
            else if maxDim == 1920 && minDim == 1080 { score += 40_000 }

            if fmt.videoFieldOfView >= maxFov - 1.5 {
                score += 60_000
            }
            score += Int(fmt.videoFieldOfView * 500)
            score -= abs((w * h) - idealArea) / 2500

            // Tie-breaker chuan Zero-Copy: Binned (gop 2x2 phan cung sang/mat) + 420v + sRGB.
            if fmt.isVideoBinned { score += 15_000 }
            if is420v { score += 8_000 }
            if fmt.supportedColorSpaces.contains(.sRGB) { score += 6_000 }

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

    /// Gan activeVideoMin/MaxFrameDuration dung thu tu (tranh loi min > max khi giam 60 -> 30fps khien iOS mo khoa phoi sang tut con 3-7fps).
    private func setDeviceFrameDurationLocked(_ device: AVCaptureDevice, duration: CMTime) {
        let curMax = device.activeVideoMaxFrameDuration
        if curMax.isValid && CMTimeCompare(duration, curMax) > 0 {
            device.activeVideoMaxFrameDuration = duration
            device.activeVideoMinFrameDuration = duration
        } else {
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
        }
    }

    private func applyDeviceFpsLocked(_ device: AVCaptureDevice?, targetFps: Int) {
        guard let device,
              let (duration, applied) = bestFrameDuration(for: device.activeFormat, desiredFps: Double(max(15, min(120, targetFps)))) else {
            return
        }
        do {
            try device.lockForConfiguration()
            setDeviceFrameDurationLocked(device, duration: duration)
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

            // Fallback an toan sau 900ms: bom 1 frame den 1280x720 de publishVideoTrack khong bao gio timeout.
            outputQueue.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self else { return }
                self.paramLock.lock()
                let pending = self.firstFrameContinuation
                self.firstFrameContinuation = nil
                self.paramLock.unlock()
                if let pending {
                    if let seed = self.makeSeedPixelBuffer(width: 1280, height: 720) {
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

    private func dequeueReusableNv12Buffer(width: Int, height: Int, pixelFormat: OSType) -> CVPixelBuffer? {
        if nv12Pool == nil || nv12PoolWidth != width || nv12PoolHeight != height || nv12PoolFmt != pixelFormat {
            nv12Pool = nil
            var pool: CVPixelBufferPool?
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 3
            ]
            let bufAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(pixelFormat),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufAttrs as CFDictionary, &pool) == kCVReturnSuccess {
                nv12Pool = pool
                nv12PoolWidth = width
                nv12PoolHeight = height
                nv12PoolFmt = pixelFormat
            }
        }
        guard let pool = nv12Pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess else { return nil }
        return out
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate (outputQueue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let srcBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        paramLock.lock()
        let paused = isStandbyPaused || !isRunning
        let minInterval = minFrameIntervalSec
        let sensorFps = currentSensorFps
        let curIr = irLevel
        let curSharp = sharpness
        let curBright = brightness
        let curFocusMode = focusModeSetting
        // O che do 120fps: dung bo dem chan/le (lay 1 bo 1) ra dung 60.00fps deu nhip ma van giu man trap 1/120s.
        sensorFrameCounter &+= 1
        let sampleAe = ((sensorFrameCounter & 1) == 0) && (curFocusMode != "lock")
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
        var measuredP95: Int? = nil
        // Zero-Copy fast path (0% CPU) khi Bo loc = 0 va Do net = 0; khi > 0 chay nguyen ban thuat toan v2.3.27 (2-scale Local IR Clarity SoftSign) tren NV12 goc (-O3)!
        if curIr == 0 && curSharp == 0 {
            if sampleAe && CVPixelBufferIsPlanar(srcBuffer) {
                CVPixelBufferLockBaseAddress(srcBuffer, .readOnly)
                if let srcY = CVPixelBufferGetBaseAddressOfPlane(srcBuffer, 0) {
                    measuredP95 = Self.measureCenterP95(
                        srcY: srcY.assumingMemoryBound(to: UInt8.self),
                        stride: CVPixelBufferGetBytesPerRowOfPlane(srcBuffer, 0),
                        width: CVPixelBufferGetWidth(srcBuffer),
                        height: CVPixelBufferGetHeight(srcBuffer)
                    )
                }
                CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly)
            }
            bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
        } else if CVPixelBufferIsPlanar(srcBuffer),
                  CVPixelBufferGetPlaneCount(srcBuffer) >= 2,
                  let ws = irWorkspace {
            let w = CVPixelBufferGetWidth(srcBuffer)
            let h = CVPixelBufferGetHeight(srcBuffer)
            let fmt = CVPixelBufferGetPixelFormatType(srcBuffer)
            if let dst = dequeueReusableNv12Buffer(width: w, height: h, pixelFormat: fmt) {
                CVPixelBufferLockBaseAddress(srcBuffer, .readOnly)
                CVPixelBufferLockBaseAddress(dst, [])
                if let srcY = CVPixelBufferGetBaseAddressOfPlane(srcBuffer, 0),
                   let srcUV = CVPixelBufferGetBaseAddressOfPlane(srcBuffer, 1),
                   let dstY = CVPixelBufferGetBaseAddressOfPlane(dst, 0),
                   let dstUV = CVPixelBufferGetBaseAddressOfPlane(dst, 1) {
                    let yPtr = srcY.assumingMemoryBound(to: UInt8.self)
                    let yStride = CVPixelBufferGetBytesPerRowOfPlane(srcBuffer, 0)
                    if sampleAe {
                        measuredP95 = Self.measureCenterP95(srcY: yPtr, stride: yStride, width: w, height: h)
                    }
                    lv_ir_process_nv12(
                        ws,
                        yPtr,
                        Int32(yStride),
                        srcUV.assumingMemoryBound(to: UInt8.self),
                        Int32(CVPixelBufferGetBytesPerRowOfPlane(srcBuffer, 1)),
                        dstY.assumingMemoryBound(to: UInt8.self),
                        Int32(CVPixelBufferGetBytesPerRowOfPlane(dst, 0)),
                        dstUV.assumingMemoryBound(to: UInt8.self),
                        Int32(CVPixelBufferGetBytesPerRowOfPlane(dst, 1)),
                        Int32(w), Int32(h),
                        0, Int32(curIr), Int32(curSharp)
                    )
                    CVPixelBufferUnlockBaseAddress(dst, [])
                    CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly)
                    bufferCapturer.capture(dst, timeStampNs: ts, rotation: ._0)
                } else {
                    CVPixelBufferUnlockBaseAddress(dst, [])
                    CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly)
                    bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
                }
            } else {
                bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
            }
        } else {
            bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
        }
        if let p95 = measuredP95 {
            stepFastHighlightGuardAE(p95: p95, now: now, brightnessLevel: curBright)
        }
        pendingCont?.resume()
    }
}
