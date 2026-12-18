import AVFoundation
import AudioToolbox
import CoreHaptics
import CoreImage
import CoreMedia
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
/// - Zero-copy fast path khi brightness=0 & irLevel=0 (0% tai GPU thua).
/// - Xu ly that SET_BRIGHTNESS (-100..+100) & SET_IR_LEVEL (0..100% don sac + tuong phan) bang Metal CIContext.
/// - Tu giam FPS & do phan giai (352x288 @ 8fps) khi nong, dung han captureSession khi standby 0 nguoi xem.
final class CameraBufferPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let videoTrack: LocalVideoTrack
    private let bufferCapturer: BufferCapturer
    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.liveview.stream.camera.session", qos: .userInitiated)
    private let outputQueue = DispatchQueue(label: "com.liveview.stream.camera.output", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let paramLock = NSLock()

    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    private var desiredPosition: AVCaptureDevice.Position = .back
    private var brightness: Int = 0       // -100..+100
    private var irLevel: Int = 0          // 0..100
    private var minFrameIntervalSec: Double = 1.0 / 15.0
    private var lastFrameSentUptime: Double = 0
    private var isStandbyPaused = false
    private var isRunning = false
    private var isHotMode = false
    private var hasCapturedFirstFrame = false
    private var firstFrameContinuation: CheckedContinuation<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?

    private(set) var usingExternalCamera = false

    override init() {
        let opts = BufferCaptureOptions(dimensions: Dimensions(width: 640, height: 480), fps: 15)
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
    }

    func start(position: AVCaptureDevice.Position, isHot: Bool) async -> Bool {
        paramLock.lock()
        desiredPosition = position
        isHotMode = isHot
        minFrameIntervalSec = isHot ? (1.0 / 8.0) : (1.0 / 15.0)
        isStandbyPaused = false
        hasCapturedFirstFrame = false
        paramLock.unlock()

        let configured = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            sessionQueue.async { [weak self] in
                guard let self else { cont.resume(returning: false); return }
                let ok = self.configureSessionLocked(position: position, isHot: isHot)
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
        let hot = isHotMode
        let standby = isStandbyPaused
        paramLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            _ = self.configureSessionLocked(position: position, isHot: hot)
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

    func applyThermalMode(isHot: Bool) {
        paramLock.lock()
        let changed = (isHotMode != isHot)
        isHotMode = isHot
        minFrameIntervalSec = isHot ? (1.0 / 8.0) : (1.0 / 15.0)
        let active = isRunning
        paramLock.unlock()

        guard changed && active else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureSession.beginConfiguration()
            let targetPreset: AVCaptureSession.Preset = isHot ? .cif352x288 : .vga640x480
            if self.captureSession.canSetSessionPreset(targetPreset) {
                self.captureSession.sessionPreset = targetPreset
            }
            self.applyDeviceFpsLocked(self.currentDevice, fps: isHot ? 8 : 15)
            self.captureSession.commitConfiguration()
        }
    }

    func pauseForStandby() {
        paramLock.lock()
        isStandbyPaused = true
        paramLock.unlock()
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

    private func configureSessionLocked(position: AVCaptureDevice.Position, isHot: Bool) -> Bool {
        let (device, isExt) = discoverCamera(position: position)
        guard let device else { return false }
        usingExternalCamera = isExt

        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        let targetPreset: AVCaptureSession.Preset = isHot ? .cif352x288 : .vga640x480
        if captureSession.canSetSessionPreset(targetPreset) {
            captureSession.sessionPreset = targetPreset
        } else if captureSession.canSetSessionPreset(.vga640x480) {
            captureSession.sessionPreset = .vga640x480
        } else if captureSession.canSetSessionPreset(.medium) {
            captureSession.sessionPreset = .medium
        }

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

        if let conn = videoOutput?.connection(with: .video) {
            if conn.isVideoOrientationSupported {
                conn.videoOrientation = .portrait
            }
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = (!isExt && position == .front)
            }
        }

        applyDeviceFpsLocked(device, fps: isHot ? 8 : 15)
        return true
    }

    private func applyDeviceFpsLocked(_ device: AVCaptureDevice?, fps: Int) {
        guard let device else { return }
        let targetFps = Double(max(6, min(30, fps)))
        let supported = device.activeFormat.videoSupportedFrameRateRanges.contains { range in
            targetFps >= range.minFrameRate && targetFps <= range.maxFrameRate
        }
        guard supported else { return }
        do {
            try device.lockForConfiguration()
            let duration = CMTime(value: 1, timescale: CMTimeScale(targetFps))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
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

            // Fallback an toan sau 900ms: bom 1 frame den 640x480 de publishVideoTrack khong bao gio timeout.
            outputQueue.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self else { return }
                self.paramLock.lock()
                let pending = self.firstFrameContinuation
                self.firstFrameContinuation = nil
                self.paramLock.unlock()
                if let pending {
                    if let seed = self.makeSeedPixelBuffer(width: 640, height: 480) {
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
        let shouldDrop = paused || (now - lastFrameSentUptime < minInterval)
        if !shouldDrop {
            lastFrameSentUptime = now
            hasCapturedFirstFrame = true
        }
        let pendingCont = (!shouldDrop) ? firstFrameContinuation : nil
        if pendingCont != nil { firstFrameContinuation = nil }
        paramLock.unlock()

        if shouldDrop { return }

        let ts = VideoCapturer.createTimeStampNs()
        if curBrightness == 0 && curIr == 0 {
            // Fast path zero-copy: KHONG cham GPU/CoreImage khi mac dinh!
            bufferCapturer.capture(srcBuffer, timeStampNs: ts, rotation: ._0)
        } else {
            let w = CVPixelBufferGetWidth(srcBuffer)
            let h = CVPixelBufferGetHeight(srcBuffer)
            if let pool = ensureBgraPool(width: w, height: h) {
                var outPb: CVPixelBuffer?
                if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outPb) == kCVReturnSuccess,
                   let dst = outPb,
                   let filter = CIFilter(name: "CIColorControls") {
                    let ciInput = CIImage(cvPixelBuffer: srcBuffer)
                    let normBright = Float(curBrightness) / 250.0
                    let normContrast: Float = curIr > 0 ? Float(0.5 + Double(curIr) / 50.0) : 1.0
                    let normSat: Float = curIr > 0 ? 0.0 : 1.0
                    filter.setValue(ciInput, forKey: kCIInputImageKey)
                    filter.setValue(normBright, forKey: kCIInputBrightnessKey)
                    filter.setValue(normContrast, forKey: kCIInputContrastKey)
                    filter.setValue(normSat, forKey: kCIInputSaturationKey)
                    if let rendered = filter.outputImage {
                        ciContext.render(rendered, to: dst)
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
        }

        pendingCont?.resume()
    }
}
