import AVFoundation
import Foundation
import LiveKit
import SwiftUI
import UIKit

@MainActor
final class SessionStore: ObservableObject {
    @Published var isAuthenticated = false
    @Published var isCheckingSession = false
    @Published var username = ""
    @Published var role = ""
    @Published var statusText = "Chưa kết nối"
    @Published var loginError = ""
    @Published var running = false
    @Published var standbyPaused = false
    @Published var speakerMuted = false

    @Published var batteryPercent: Int = -1
    @Published var thermalLabel: String = "Mát"
    @Published var thermalIsFair = false
    @Published var thermalIsWarn = false
    @Published var thermalIsCritical = false
    @Published var cameraPosition: AVCaptureDevice.Position = .back
    @Published var usingExternalCamera = false
    @Published var showDimOverlay = false
    @Published var permissionDeniedMessage = ""
    private var savedScreenBrightness: CGFloat?
    private var isTerminatingOnLeave = false
    private var exitBgTaskId: UIBackgroundTaskIdentifier = .invalid

    @Published var activePublisher = ""
    @Published var adminWantedPublisher = ""
    @Published var adminAccounts: [AdminAccountItem] = []
    @Published var telemetryByPublisher: [String: PublisherTelemetry] = [:]
    @Published var remoteVideoTrack: VideoTrack?

    var activePublisherTelemetry: PublisherTelemetry? {
        guard !activePublisher.isEmpty else { return nil }
        return telemetryByPublisher[activePublisher]
    }
    @Published var brightnessLevel: Double = 0
    @Published var filterLevel: Double = 0
    @Published var sharpnessLevel: Double = 0
    @Published var focusMode: String = "near"
    @Published var focusPosition: Double = {
        if let saved = UserDefaults.standard.object(forKey: "lv_ios_manual_lens_pos") as? NSNumber {
            return Double(max(0, min(100, Int(round(saved.floatValue * 100.0)))))
        }
        return 72
    }()
    @Published var targetFps: Int = 30

    private var token = ""
    private var publisherSessionId = ""
    private var handledCommandIds = Set<String>()
    private var room: Room?
    private var cameraPipeline: CameraBufferPipeline?
    private var publishedVideoTrack: LocalTrackPublication?
    private var fpsSwitchTask: Task<Void, Never>?
    private let haptics = HapticFeedbackPlayer()
    private var userStoppedManually = false
    private var heartbeatTask: Task<Void, Never>?
    private var sseTask: Task<Void, Never>?
    private var standbyTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var brightnessSliderTask: Task<Void, Never>?
    private var filterSliderTask: Task<Void, Never>?
    private var sharpnessSliderTask: Task<Void, Never>?
    private var focusSliderTask: Task<Void, Never>?

    private let defaults = UserDefaults.standard
    private let kToken = "lv_ios_token"
    private let kUser = "lv_ios_user"
    private let kRole = "lv_ios_role"
    private let kBlackoutArmed = "lv_ios_blackout_armed"

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateDeviceTelemetry()
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateDeviceTelemetry() }
        }
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateDeviceTelemetry() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.restoreBrightnessWhileLeavingForeground() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleAppEnteredBackground() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            // Ghi xoa dong bo ngay tren main thread khi bi vuot tat nong luc dang an man hinh den.
            let ud = UserDefaults.standard
            if ud.bool(forKey: "lv_ios_blackout_armed") {
                KeychainTokenStore.clear()
                ud.removeObject(forKey: "lv_ios_token")
                ud.removeObject(forKey: "lv_ios_user")
                ud.removeObject(forKey: "lv_ios_role")
                ud.removeObject(forKey: "lv_ios_blackout_armed")
                ud.synchronize()
            }
        }
    }

    func updateDeviceTelemetry() {
        let lvl = UIDevice.current.batteryLevel
        batteryPercent = lvl >= 0 ? Int(round(lvl * 100)) : -1
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:
            thermalLabel = "Mát"
            thermalIsFair = false
            thermalIsWarn = false
            thermalIsCritical = false
        case .fair:
            thermalLabel = "Ấm nhẹ"
            thermalIsFair = true
            thermalIsWarn = false
            thermalIsCritical = false
        case .serious:
            thermalLabel = "Đang nóng"
            thermalIsFair = false
            thermalIsWarn = true
            thermalIsCritical = false
        case .critical:
            thermalLabel = "Quá nhiệt"
            thermalIsFair = false
            thermalIsWarn = true
            thermalIsCritical = true
        @unknown default:
            thermalLabel = "Ổn định"
            thermalIsFair = false
            thermalIsWarn = false
            thermalIsCritical = false
        }
        // Ha nhiet som ngay tu muc .fair (60 -> 30fps), .serious (24fps), .critical (15fps) de may luon mat.
        if role == "publisher" && running {
            cameraPipeline?.applyThermalMode(isCritical: thermalIsCritical, isWarmOrHot: thermalIsWarn, isFair: thermalIsFair)
        }
    }

    // Kiem tra online bat buoc moi lan mo app / quay lai foreground (KHONG tin cache local).
    func restoreSessionOnline() async {
        // Neu lan truoc thoat app / tat nguon trong luc dang an man hinh den -> xoa phien & bat dang nhap lai.
        if defaults.bool(forKey: kBlackoutArmed) {
            clearSavedCredentialsSync()
            return
        }
        var savedToken = KeychainTokenStore.load()
        if savedToken.isEmpty, let legacy = defaults.string(forKey: kToken), !legacy.isEmpty {
            // Tu dong di chuyen token tu UserDefaults cu sang iOS Keychain ma hoa phan cung & xoa ban ro.
            KeychainTokenStore.save(legacy)
            defaults.removeObject(forKey: kToken)
            savedToken = legacy
        }
        guard !savedToken.isEmpty else { return }
        isCheckingSession = true
        defer { isCheckingSession = false }
        do {
            let me = try await ServerApi.me(token: savedToken)
            token = savedToken
            username = me.username
            role = me.role
            defaults.set(me.username, forKey: kUser)
            defaults.set(me.role, forKey: kRole)
            isAuthenticated = true
            startWorkspaceForCurrentRole()
        } catch let err as ServerAPIError {
            if ServerApi.isTerminalAuthCode(err.code) {
                forceLogout(message: ServerApi.friendlyError(err.code))
            } else {
                loginError = "Không thể xác thực trực tuyến: \(ServerApi.friendlyError(err.code))"
            }
        } catch {
            loginError = "Không thể kết nối máy chủ: \(error.localizedDescription)"
        }
    }

    func verifyOnlineOnForeground() async {
        guard isAuthenticated, !token.isEmpty else { return }
        do {
            let me = try await ServerApi.me(token: token)
            if me.role != role {
                role = me.role
                defaults.set(me.role, forKey: kRole)
                startWorkspaceForCurrentRole()
            }
        } catch let err as ServerAPIError {
            if ServerApi.isTerminalAuthCode(err.code) {
                forceLogout(message: ServerApi.friendlyError(err.code))
            }
        } catch {}
    }

    func login(user: String, password: String) async {
        let cleanUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            loginError = "Nhập đầy đủ tên đăng nhập và mật khẩu"
            return
        }
        isCheckingSession = true
        loginError = ""
        defer { isCheckingSession = false }
        do {
            let res = try await ServerApi.login(username: cleanUser, password: password)
            token = res.accessToken
            username = cleanUser
            role = res.role
            KeychainTokenStore.save(token)
            defaults.removeObject(forKey: kToken)
            defaults.set(username, forKey: kUser)
            defaults.set(role, forKey: kRole)
            isAuthenticated = true
            startWorkspaceForCurrentRole()
        } catch let err as ServerAPIError {
            loginError = ServerApi.friendlyError(err.code)
        } catch {
            loginError = error.localizedDescription
        }
    }

    func startWorkspaceForCurrentRole() {
        startSseLoop()
        switch role {
        case "publisher":
            Task { await startPublisher() }
        case "admin":
            Task { await refreshAdminAccounts() }
            startPollLoop(isAdmin: true)
        default:
            Task { await autoConnectViewer() }
            startPollLoop(isAdmin: false)
        }
    }

    func logout() {
        userStoppedManually = true
        reconnectTask?.cancel(); reconnectTask = nil
        Task {
            await stopActiveSession(releaseOnServer: true)
            forceLogout(message: "")
        }
    }

    func stopPublisherManually() {
        userStoppedManually = true
        reconnectTask?.cancel(); reconnectTask = nil
        Task {
            await stopActiveSession(releaseOnServer: true)
            statusText = "Đã dừng phát trực tiếp"
        }
    }

    private func forceLogout(message: String) {
        userStoppedManually = true
        sseTask?.cancel(); sseTask = nil
        pollTask?.cancel(); pollTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        standbyTask?.cancel(); standbyTask = nil
        reconnectTask?.cancel(); reconnectTask = nil
        Task { await disconnectRoomOnly() }
        clearSavedCredentialsSync()
        token = ""
        username = ""
        role = ""
        publisherSessionId = ""
        activePublisher = ""
        adminWantedPublisher = ""
        telemetryByPublisher.removeAll()
        remoteVideoTrack = nil
        running = false
        standbyPaused = false
        disableDimScreen()
        isAuthenticated = false
        if !message.isEmpty { loginError = message }
    }

    private func clearSavedCredentialsSync() {
        KeychainTokenStore.clear()
        defaults.removeObject(forKey: kToken)
        defaults.removeObject(forKey: kUser)
        defaults.removeObject(forKey: kRole)
        defaults.removeObject(forKey: kBlackoutArmed)
        defaults.synchronize()
    }

    // MARK: - Publisher (Bản Thu iOS)

    func enableDimScreen() {
        if savedScreenBrightness == nil {
            savedScreenBrightness = UIScreen.main.brightness
        }
        UIScreen.main.brightness = 0.0
        defaults.set(true, forKey: kBlackoutArmed)
        defaults.synchronize()
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            showDimOverlay = true
        }
    }

    func disableDimScreen() {
        defaults.removeObject(forKey: kBlackoutArmed)
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            showDimOverlay = false
        }
        if let prev = savedScreenBrightness {
            UIScreen.main.brightness = prev
            savedScreenBrightness = nil
        }
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if showDimOverlay {
                UIScreen.main.brightness = 0.0
            }
            if role == "publisher" && running && !standbyPaused {
                cameraPipeline?.resumeIfNeededAfterForeground()
            }
            Task { await verifyOnlineOnForeground() }
        case .inactive:
            restoreBrightnessWhileLeavingForeground()
        case .background:
            handleAppEnteredBackground()
        default:
            break
        }
    }

    /// Khoi phuc do sang ngay tai willResignActive/.inactive (truoc khi iOS khoa API chinh do sang o background).
    /// Khong xoa savedScreenBrightness o day de neu nguoi dung huy vuot quay lai .active thi van keo lai 0.0 duoc.
    private func restoreBrightnessWhileLeavingForeground() {
        if let prev = savedScreenBrightness {
            UIScreen.main.brightness = prev
        }
    }

    /// Khi o che do Phat ma nguoi dung vuot ra Home hoac bam nut khoa may:
    /// tra lai do sang man hinh, dung sach Camera/Micro/LiveKit, nha phien tren server va thoat han app.
    /// Neu dang o Man hinh den (showDimOverlay == true) -> dang xuat tai khoan luon truoc khi thoat.
    private func handleAppEnteredBackground() {
        if let prev = savedScreenBrightness {
            UIScreen.main.brightness = prev
            savedScreenBrightness = nil
        }
        if role == "publisher" && (showDimOverlay || running) {
            terminatePublisherOnLeaveOrLock(logoutAccount: showDimOverlay)
            return
        }
        if running {
            configureAudioSession(isPublisher: false)
        }
    }

    private func terminatePublisherOnLeaveOrLock(logoutAccount: Bool) {
        guard !isTerminatingOnLeave else { return }
        isTerminatingOnLeave = true
        userStoppedManually = true

        reconnectTask?.cancel(); reconnectTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        standbyTask?.cancel(); standbyTask = nil
        sseTask?.cancel(); sseTask = nil
        pollTask?.cancel(); pollTask = nil

        let oldSid = publisherSessionId
        let oldTok = token
        publisherSessionId = ""
        running = false
        standbyPaused = false
        UIApplication.shared.isIdleTimerDisabled = false

        if logoutAccount {
            // Xoa va ep ghi dia (synchronize) ngay truoc khi exit(0) de lan mo sau luon ra man hinh Dang nhap.
            clearSavedCredentialsSync()
            token = ""
            username = ""
            role = ""
            activePublisher = ""
            adminWantedPublisher = ""
            telemetryByPublisher.removeAll()
            isAuthenticated = false
        }

        fpsSwitchTask?.cancel(); fpsSwitchTask = nil
        publishedVideoTrack = nil
        cameraPipeline?.stop()
        cameraPipeline = nil

        AudioManager.shared.sessionConfiguration = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        let activeRoom = room
        room = nil

        exitBgTaskId = UIApplication.shared.beginBackgroundTask(withName: "LiveViewCleanExit") { [weak self] in
            Task { @MainActor in self?.finishCleanExit() }
        }

        // Gioi han toi da 1.0s de khong bao gio bi treo ke ca khi mat mang.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            Task { @MainActor in self?.finishCleanExit() }
        }

        Task {
            if let activeRoom {
                await activeRoom.disconnect()
            }
            if !oldSid.isEmpty && !oldTok.isEmpty {
                await ServerApi.releasePublisher(token: oldTok, sessionId: oldSid)
            }
            self.finishCleanExit()
        }
    }

    private func finishCleanExit() {
        if exitBgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(exitBgTaskId)
            exitBgTaskId = .invalid
        }
        exit(0)
    }

    private func ensurePublisherPermissions() async -> Bool {
        let camStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let camGranted: Bool
        if camStatus == .authorized {
            camGranted = true
        } else if camStatus == .notDetermined {
            camGranted = await AVCaptureDevice.requestAccess(for: .video)
        } else {
            camGranted = false
        }

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micGranted: Bool
        if micStatus == .authorized {
            micGranted = true
        } else if micStatus == .notDetermined {
            micGranted = await AVCaptureDevice.requestAccess(for: .audio)
        } else {
            micGranted = false
        }

        if !camGranted || !micGranted {
            var missing: [String] = []
            if !camGranted { missing.append("Camera") }
            if !micGranted { missing.append("Micro") }
            permissionDeniedMessage = "Thiếu quyền \(missing.joined(separator: " & ")). Hãy mở Cài đặt iOS → LiveView để cấp quyền rồi bấm Kết nối lại."
            statusText = "Thiếu quyền \(missing.joined(separator: " & "))"
            return false
        }
        permissionDeniedMessage = ""
        return true
    }

    private func schedulePublisherAutoReconnect(delaySeconds: UInt64 = 4) {
        guard role == "publisher", isAuthenticated, !token.isEmpty, !userStoppedManually else { return }
        guard reconnectTask == nil else { return }
        statusText = "Mất kết nối — tự động phát lại sau \(delaySeconds)s…"
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            guard let self else { return }
            let cancelled = Task.isCancelled
            self.reconnectTask = nil
            if cancelled || self.userStoppedManually || !self.isAuthenticated || self.role != "publisher" { return }
            await self.startPublisher()
        }
    }

    private func makeVideoPublishOptions(for fps: Int) -> VideoPublishOptions {
        let outFps = (fps <= 40) ? 30 : 60
        // 2.2 Mbps @ 30fps / 2.6 Mbps @ 60fps + .maintainResolution: khoa cung net 720x1280 (khong tut ve 540x960 gay mo long dia).
        let maxBitrate = (outFps <= 30) ? 2_200_000 : 2_600_000
        return VideoPublishOptions(
            encoding: VideoEncoding(maxBitrate: maxBitrate, maxFps: outFps),
            simulcast: false,
            preferredCodec: .h264,
            degradationPreference: .maintainResolution
        )
    }

    func startPublisher() async {
        userStoppedManually = false
        reconnectTask?.cancel(); reconnectTask = nil
        await stopActiveSession(releaseOnServer: true)
        guard !token.isEmpty else { return }
        guard await ensurePublisherPermissions() else { return }

        statusText = "Đang khởi tạo kênh phát…"
        handledCommandIds.removeAll()
        UIApplication.shared.isIdleTimerDisabled = true

        do {
            updateDeviceTelemetry()
            let batState = UIDevice.current.batteryState
            let isCharging = (batState == .charging || batState == .full)
            let claim = try await ServerApi.claimPublisher(
                token: token,
                deviceKey: "",
                batteryPercent: batteryPercent,
                charging: isCharging,
                thermalLabel: thermalLabel
            )
            publisherSessionId = claim.sessionId
            configureAudioSession(isPublisher: true)

            let liveRoom = Room(delegate: self)
            room = liveRoom
            let videoPublishOpts = makeVideoPublishOptions(for: targetFps)
            let roomOptions = RoomOptions(
                defaultAudioCaptureOptions: AudioCaptureOptions(
                    echoCancellation: false,
                    noiseSuppression: false,
                    autoGainControl: true
                ),
                defaultVideoPublishOptions: videoPublishOpts,
                defaultAudioPublishOptions: AudioPublishOptions(
                    encoding: .presetSpeech,
                    dtx: true
                ),
                dynacast: true,
                suspendLocalVideoTracksInBackground: false
            )
            try await liveRoom.connect(url: claim.url, token: claim.token, roomOptions: roomOptions)
            _ = try await liveRoom.localParticipant.setMicrophone(enabled: true)

            let pipeline = CameraBufferPipeline(initialFps: targetFps)
            pipeline.setBrightness(Int(brightnessLevel))
            pipeline.setIrLevel(Int(filterLevel))
            pipeline.setSharpness(Int(sharpnessLevel))
            pipeline.setFocus(mode: focusMode, positionPercent: Int(focusPosition))
            cameraPipeline = pipeline
            let camStarted = await pipeline.start(position: cameraPosition, isCritical: thermalIsCritical, isWarmOrHot: thermalIsWarn, isFair: thermalIsFair)
            guard camStarted else {
                throw NSError(domain: "LiveView", code: -1, userInfo: [NSLocalizedDescriptionKey: "Không khởi động được camera thiết bị"])
            }
            usingExternalCamera = pipeline.usingExternalCamera
            publishedVideoTrack = try await liveRoom.localParticipant.publish(
                videoTrack: pipeline.videoTrack,
                options: videoPublishOpts
            )
            running = true
            standbyPaused = false
            let fpsTag = "\(pipeline.activeDimensionsText) · \(pipeline.activeFps)fps"
            statusText = usingExternalCamera ? "Đang phát trực tiếp (Camera ngoài · \(fpsTag)) · Âm thanh BẬT" : "Đang phát trực tiếp (\(fpsTag)) · Âm thanh BẬT"
            startPublisherHeartbeat(intervalMs: claim.heartbeatIntervalMs ?? 5000)
            evaluatePublisherStandby()
        } catch let err as ServerAPIError {
            if err.code.contains("SLOT_OCCUPIED") || err.code.contains("PUBLISHER_LOCKED_TO_OTHER_DEVICE") {
                if let switched = try? await ServerApi.switchRole(token: token, role: "viewer") {
                    token = switched.accessToken
                    role = "viewer"
                    KeychainTokenStore.save(token)
                    defaults.removeObject(forKey: kToken)
                    defaults.set("viewer", forKey: kRole)
                    statusText = "Slot phát đã ghim thiết bị khác — chuyển sang chế độ Xem."
                    startWorkspaceForCurrentRole()
                    return
                }
            }
            if ServerApi.isTerminalAuthCode(err.code) {
                forceLogout(message: ServerApi.friendlyError(err.code))
                return
            }
            await stopActiveSession(releaseOnServer: false)
            statusText = "Không thể phát: \(ServerApi.friendlyError(err.code))"
            schedulePublisherAutoReconnect(delaySeconds: 5)
        } catch {
            await stopActiveSession(releaseOnServer: false)
            statusText = "Lỗi phát trực tiếp: \(error.localizedDescription)"
            schedulePublisherAutoReconnect(delaySeconds: 5)
        }
    }

    func switchPublisherCamera() {
        cameraPosition = (cameraPosition == .back) ? .front : .back
        cameraPipeline?.switchPosition(cameraPosition)
    }

    func applyLocalPublisherFocus(mode: String, positionPercent: Int? = nil) {
        focusMode = mode
        if let pos = positionPercent {
            focusPosition = Double(max(0, min(100, pos)))
        }
        cameraPipeline?.setFocus(mode: mode, positionPercent: Int(focusPosition))
    }

    func applyLocalPublisherSharpness(_ level: Int) {
        let clamped = max(0, min(100, level))
        sharpnessLevel = Double(clamped)
        cameraPipeline?.setSharpness(clamped)
    }

    func applyLocalPublisherFps(_ fps: Int) {
        switchPublisherFps(fps)
    }

    private func switchPublisherFps(_ rawFps: Int) {
        let normalized = (rawFps >= 100) ? 120 : ((rawFps <= 40) ? 30 : 60)
        let oldOutFps = (targetFps <= 40) ? 30 : 60
        let newOutFps = (normalized <= 40) ? 30 : 60
        targetFps = normalized
        statusText = "Tốc độ khung hình: \(normalized) fps"

        guard role == "publisher", running, let liveRoom = room else { return }
        if oldOutFps == newOutFps {
            // Chuyen 60 <-> 120 (cung dau ra 60fps) -> doi tai cho khong can republish.
            cameraPipeline?.setTargetFps(normalized)
            return
        }

        // Chuyen giua 30 <-> 60/120: dung han camera cu -> unpublish track cu -> tao pipeline & publish moi (khong ngat mic).
        fpsSwitchTask?.cancel()
        fpsSwitchTask = Task { [weak self] in
            guard let self else { return }
            if let oldPipeline = self.cameraPipeline {
                self.cameraPipeline = nil
                await oldPipeline.stopAndWait()
            }
            if let oldPub = self.publishedVideoTrack {
                self.publishedVideoTrack = nil
                try? await liveRoom.localParticipant.unpublish(publication: oldPub)
            }
            guard !Task.isCancelled, self.running, self.role == "publisher", self.room === liveRoom else { return }

            let newPipeline = CameraBufferPipeline(initialFps: normalized)
            newPipeline.setBrightness(Int(self.brightnessLevel))
            newPipeline.setIrLevel(Int(self.filterLevel))
            newPipeline.setSharpness(Int(self.sharpnessLevel))
            newPipeline.setFocus(mode: self.focusMode, positionPercent: Int(self.focusPosition))
            self.cameraPipeline = newPipeline
            let ok = await newPipeline.start(
                position: self.cameraPosition,
                isCritical: self.thermalIsCritical,
                isWarmOrHot: self.thermalIsWarn,
                isFair: self.thermalIsFair
            )
            guard ok, !Task.isCancelled, self.running, self.room === liveRoom else { return }
            if self.standbyPaused {
                newPipeline.pauseForStandby()
            }
            let opts = self.makeVideoPublishOptions(for: normalized)
            self.publishedVideoTrack = try? await liveRoom.localParticipant.publish(
                videoTrack: newPipeline.videoTrack,
                options: opts
            )
            self.statusText = "Tốc độ khung hình: \(normalized) fps (\(newPipeline.activeDimensionsText))"
        }
    }

    private func evaluatePublisherStandby() {
        guard role == "publisher", running, let liveRoom = room else { return }
        let viewerCount = liveRoom.remoteParticipants.count
        if viewerCount > 0 {
            standbyTask?.cancel(); standbyTask = nil
            if standbyPaused {
                standbyPaused = false
                cameraPipeline?.resumeFromStandby()
            }
            statusText = "Đang phát trực tiếp (\(viewerCount) người đang xem)"
        } else {
            guard standbyTask == nil else { return }
            standbyTask = Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if Task.isCancelled { return }
                guard role == "publisher", running, let curRoom = room, curRoom === liveRoom, curRoom.remoteParticipants.isEmpty else { return }
                standbyPaused = true
                cameraPipeline?.pauseForStandby()
                statusText = "Đang trực tuyến · Chế độ chờ mát máy (0 người xem)"
            }
        }
    }

    private func startPublisherHeartbeat(intervalMs: Int) {
        heartbeatTask?.cancel()
        let clampedMs = max(3000, min(10000, intervalMs))
        heartbeatTask = Task {
            while !Task.isCancelled && running && role == "publisher" {
                try? await Task.sleep(nanoseconds: UInt64(clampedMs) * 1_000_000)
                if Task.isCancelled || !running { break }
                do {
                    updateDeviceTelemetry()
                    let batState = UIDevice.current.batteryState
                    let isCharging = (batState == .charging || batState == .full)
                    _ = try await ServerApi.heartbeat(
                        token: token,
                        sessionId: publisherSessionId,
                        batteryPercent: batteryPercent,
                        charging: isCharging,
                        thermalLabel: thermalLabel
                    )
                } catch let err as ServerAPIError {
                    if ServerApi.isTerminalAuthCode(err.code) {
                        forceLogout(message: ServerApi.friendlyError(err.code))
                        break
                    }
                    if err.code.contains("LEASE_LOST") {
                        await stopActiveSession(releaseOnServer: false)
                        schedulePublisherAutoReconnect(delaySeconds: 3)
                        break
                    }
                    statusText = "Mất nhịp kết nối: \(ServerApi.friendlyError(err.code))"
                } catch {}
            }
        }
    }

    // MARK: - Viewer & Admin

    func autoConnectViewer() async {
        guard !token.isEmpty, role == "viewer" else { return }
        do {
            let sessions = try await ServerApi.listSessions(token: token)
            guard let first = sessions.first else {
                if !activePublisher.isEmpty { telemetryByPublisher.removeValue(forKey: activePublisher) }
                statusText = "Đang chờ kênh phát trực tuyến…"
                return
            }
            if let tel = first.telemetry, tel.hasData {
                telemetryByPublisher[first.publisher] = tel
            }
            await connectViewer(publisher: first.publisher, isAdmin: false)
        } catch let err as ServerAPIError {
            if ServerApi.isTerminalAuthCode(err.code) {
                forceLogout(message: ServerApi.friendlyError(err.code))
            } else {
                statusText = "Đang chờ kênh phát: \(ServerApi.friendlyError(err.code))"
            }
        } catch {
            statusText = "Đang chờ kênh phát…"
        }
    }

    func refreshAdminAccounts() async {
        guard !token.isEmpty, role == "admin" else { return }
        do {
            let list = try await ServerApi.listAdminUsers(token: token)
            let sorted = list
                .filter { !$0.roles.contains("admin") }
                .sorted { a, b in
                    if a.online != b.online { return a.online && !b.online }
                    return a.username.localizedCaseInsensitiveCompare(b.username) == .orderedAscending
                }
            adminAccounts = sorted
            for acc in sorted {
                if acc.online, let tel = acc.activeSession?.telemetry, tel.hasData {
                    telemetryByPublisher[acc.username] = tel
                } else if !acc.online {
                    telemetryByPublisher.removeValue(forKey: acc.username)
                }
            }
            if !adminWantedPublisher.isEmpty,
               let wanted = sorted.first(where: { $0.username == adminWantedPublisher && $0.online }),
               (!running || activePublisher != wanted.username) {
                await connectViewer(publisher: wanted.username, isAdmin: true)
            }
            if !running {
                let on = sorted.filter(\.online).count
                statusText = "\(on) / \(sorted.count) kênh đang trực tuyến"
            }
        } catch let err as ServerAPIError {
            if ServerApi.isTerminalAuthCode(err.code) {
                forceLogout(message: ServerApi.friendlyError(err.code))
            }
        } catch {}
    }

    func connectViewer(publisher: String, isAdmin: Bool) async {
        await stopActiveSession(releaseOnServer: false)
        guard !token.isEmpty else { return }
        activePublisher = publisher
        if isAdmin { adminWantedPublisher = publisher }
        statusText = "Đang kết nối tới \(publisher)…"
        UIApplication.shared.isIdleTimerDisabled = true

        do {
            let join = try await ServerApi.joinViewer(token: token, publisher: publisher, deviceKey: "")
            configureAudioSession(isPublisher: false)
            let liveRoom = Room(delegate: self)
            room = liveRoom
            try await liveRoom.connect(url: join.url, token: join.token)
            running = true
            statusText = "Đang xem trực tiếp \(publisher)"
            attachExistingRemoteVideo(liveRoom)
            startViewerOnlineCheckLoop()
        } catch let err as ServerAPIError {
            if ServerApi.isTerminalAuthCode(err.code) {
                forceLogout(message: ServerApi.friendlyError(err.code))
                return
            }
            running = false
            statusText = "Chưa kết nối: \(ServerApi.friendlyError(err.code))"
        } catch {
            running = false
            statusText = "Lỗi kết nối: \(error.localizedDescription)"
        }
    }

    func toggleSpeaker() {
        speakerMuted.toggle()
        if let liveRoom = room {
            for p in liveRoom.remoteParticipants.values {
                for pub in p.audioTracks {
                    if let remoteAudio = pub.track as? RemoteAudioTrack {
                        remoteAudio.volume = speakerMuted ? 0.0 : 1.0
                    }
                }
            }
        }
    }

    func sendCommand(_ type: String, details: [String: Any] = [:]) {
        let target = activePublisher
        guard !target.isEmpty, !token.isEmpty else {
            statusText = "Chưa chọn kênh phát nào"
            return
        }
        let isAdmin = (role == "admin")
        Task {
            do {
                try await ServerApi.sendControl(token: token, publisher: target, type: type, isAdmin: isAdmin, details: details)
                switch type {
                case "R1": statusText = "Đã gửi R1 (1 nhịp) tới \(target)"
                case "R2": statusText = "Đã gửi R2 (2 nhịp) tới \(target)"
                case "R3": statusText = "Đã gửi R3 (3 nhịp) tới \(target)"
                case "R4": statusText = "Đã gửi R4 (4 nhịp) tới \(target)"
                default: break
                }
            } catch let err as ServerAPIError {
                if ServerApi.isTerminalAuthCode(err.code) {
                    forceLogout(message: ServerApi.friendlyError(err.code))
                } else {
                    statusText = "Gửi lệnh lỗi: \(ServerApi.friendlyError(err.code))"
                }
            } catch {}
        }
    }

    func queueBrightness(_ level: Int) {
        brightnessSliderTask?.cancel()
        brightnessSliderTask = Task {
            try? await Task.sleep(nanoseconds: 70_000_000)
            if !Task.isCancelled { sendCommand("SET_BRIGHTNESS", details: ["brightness": level]) }
        }
    }

    func queueFilter(_ pct: Int) {
        filterSliderTask?.cancel()
        filterSliderTask = Task {
            try? await Task.sleep(nanoseconds: 70_000_000)
            if !Task.isCancelled { sendCommand("SET_IR_LEVEL", details: ["level": pct]) }
        }
    }

    func queueSharpness(_ level: Int) {
        sharpnessSliderTask?.cancel()
        let clamped = max(0, min(100, level))
        sharpnessSliderTask = Task {
            try? await Task.sleep(nanoseconds: 70_000_000)
            if !Task.isCancelled { sendCommand("SET_SHARPNESS", details: ["level": clamped]) }
        }
    }

    func selectViewerFocusMode(_ mode: String) {
        focusMode = mode
        if mode == "manual" {
            let pos = max(0, min(100, Int(focusPosition)))
            sendCommand("SET_FOCUS", details: ["mode": "manual", "position": pos])
        } else {
            sendCommand("SET_FOCUS", details: ["mode": mode])
        }
    }

    func selectViewerFps(_ fps: Int) {
        let normalized = (fps >= 100) ? 120 : ((fps <= 40) ? 30 : 60)
        targetFps = normalized
        sendCommand("SET_FPS", details: ["fps": normalized])
    }

    func queueViewerFocusPosition(_ pos: Int) {
        focusMode = "manual"
        let clamped = max(0, min(100, pos))
        focusSliderTask?.cancel()
        focusSliderTask = Task {
            try? await Task.sleep(nanoseconds: 70_000_000)
            if !Task.isCancelled { sendCommand("SET_FOCUS", details: ["mode": "manual", "position": clamped]) }
        }
    }

    func stopActiveSession(releaseOnServer: Bool) async {
        heartbeatTask?.cancel(); heartbeatTask = nil
        standbyTask?.cancel(); standbyTask = nil
        let oldSid = publisherSessionId
        let oldTok = token
        let wasPub = (role == "publisher")
        publisherSessionId = ""
        running = false
        standbyPaused = false
        remoteVideoTrack = nil
        UIApplication.shared.isIdleTimerDisabled = false
        await disconnectRoomOnly()
        if releaseOnServer && wasPub && !oldSid.isEmpty && !oldTok.isEmpty {
            await ServerApi.releasePublisher(token: oldTok, sessionId: oldSid)
        }
    }

    private func disconnectRoomOnly() async {
        fpsSwitchTask?.cancel(); fpsSwitchTask = nil
        publishedVideoTrack = nil
        cameraPipeline?.stop()
        cameraPipeline = nil
        if let active = room {
            // Clear `room` truoc khi disconnect() de didDisconnectWithError khong bat auto-reconnect gia khi dung chu dong.
            room = nil
            await active.disconnect()
        }
    }

    // MARK: - SSE & Online Polling

    private func startSseLoop() {
        sseTask?.cancel()
        sseTask = Task {
            while !Task.isCancelled && isAuthenticated && !token.isEmpty {
                do {
                    try await ServerApi.listenEvents(token: token) { [weak self] event, rawData in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let payload = (try? JSONSerialization.jsonObject(with: rawData) as? [String: Any]) ?? [:]
                            switch event {
                            case "force_logout":
                                let reason = (payload["reason"] as? String) ?? "SESSION_REVOKED"
                                self.forceLogout(message: ServerApi.friendlyError(reason))
                            case "sessions_updated", "users_updated":
                                if self.role == "admin" {
                                    await self.refreshAdminAccounts()
                                } else if event == "sessions_updated" && self.role == "viewer" && !self.running {
                                    await self.autoConnectViewer()
                                }
                            case "telemetry_updated":
                                if let pub = payload["publisher"] as? String, !pub.isEmpty,
                                   let telObj = payload["telemetry"],
                                   let telBytes = try? JSONSerialization.data(withJSONObject: telObj),
                                   let parsed = try? JSONDecoder().decode(PublisherTelemetry.self, from: telBytes),
                                   parsed.hasData {
                                    self.telemetryByPublisher[pub] = parsed
                                }
                            default:
                                break
                            }
                        }
                    }
                } catch let err as ServerAPIError {
                    if ServerApi.isTerminalAuthCode(err.code) {
                        forceLogout(message: ServerApi.friendlyError(err.code))
                        break
                    }
                } catch {}
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func startPollLoop(isAdmin: Bool) {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled && isAuthenticated {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                if isAdmin {
                    await refreshAdminAccounts()
                } else if !running {
                    await autoConnectViewer()
                }
            }
        }
    }

    private func startViewerOnlineCheckLoop() {
        heartbeatTask?.cancel()
        heartbeatTask = Task {
            while !Task.isCancelled && running && role != "publisher" {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled || !running { break }
                do {
                    _ = try await ServerApi.me(token: token)
                } catch let err as ServerAPIError {
                    if ServerApi.isTerminalAuthCode(err.code) {
                        forceLogout(message: ServerApi.friendlyError(err.code))
                        break
                    }
                } catch {}
            }
        }
    }

    // MARK: - Hardware Helpers

    private func configureAudioSession(isPublisher: Bool) {
        // Khoa cau hinh qua LiveKit AudioManager.shared de SDK KHONG ghi de ve mode .videoChat/.voiceChat (tranh bop mic thu xa!).
        if isPublisher {
            AudioManager.shared.sessionConfiguration = AudioSessionConfiguration(
                category: .playAndRecord,
                categoryOptions: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP, .mixWithOthers],
                mode: .videoRecording
            )
        } else {
            AudioManager.shared.sessionConfiguration = AudioSessionConfiguration(
                category: .playback,
                categoryOptions: [.mixWithOthers],
                mode: .default
            )
        }
        let session = AVAudioSession.sharedInstance()
        do {
            if isPublisher {
                try session.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP, .mixWithOthers])
            } else {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setActive(true)
        } catch {}
    }

    private func attachExistingRemoteVideo(_ liveRoom: Room) {
        for p in liveRoom.remoteParticipants.values {
            for pub in p.videoTracks {
                if let vt = pub.track as? VideoTrack {
                    remoteVideoTrack = vt
                    break
                }
            }
            for pub in p.audioTracks {
                if let at = pub.track as? RemoteAudioTrack {
                    at.volume = speakerMuted ? 0.0 : 1.0
                }
            }
        }
    }

    private func handleIncomingPublisherCommand(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmdId = obj["commandId"] as? String, !cmdId.isEmpty,
              let sid = obj["sessionId"] as? String, sid == publisherSessionId,
              handledCommandIds.insert(cmdId).inserted,
              let type = obj["type"] as? String else { return }

        switch type {
        case "R1":
            haptics.playPulses(count: 1)
            statusText = "Đã nhận R1 (1 nhịp)"
        case "R2":
            haptics.playPulses(count: 2)
            statusText = "Đã nhận R2 (2 nhịp)"
        case "R3":
            haptics.playPulses(count: 3)
            statusText = "Đã nhận R3 (3 nhịp)"
        case "R4":
            haptics.playPulses(count: 4)
            statusText = "Đã nhận R4 (4 nhịp)"
        case "SET_BRIGHTNESS":
            let level = (obj["brightness"] as? NSNumber)?.intValue ?? 0
            brightnessLevel = Double(max(-100, min(100, level)))
            cameraPipeline?.setBrightness(level)
            statusText = "Độ sáng khung hình: \(level)"
        case "SET_IR_LEVEL":
            let level = max(0, min(100, (obj["level"] as? NSNumber)?.intValue ?? 0))
            filterLevel = Double(level)
            cameraPipeline?.setIrLevel(level)
            statusText = "Bộ lọc hình ảnh: \(level)%"
        case "SET_SHARPNESS":
            let level = max(0, min(100, (obj["level"] as? NSNumber)?.intValue ?? 0))
            sharpnessLevel = Double(level)
            cameraPipeline?.setSharpness(level)
            statusText = "Độ nét hình ảnh: \(level)%"
        case "SET_FPS":
            let raw = (obj["fps"] as? NSNumber)?.intValue ?? 60
            switchPublisherFps(raw)
        case "SET_FOCUS":
            let mode = (obj["mode"] as? String) ?? "auto"
            let pos = (obj["position"] as? NSNumber)?.intValue
            let fx = (obj["x"] as? NSNumber)?.doubleValue
            let fy = (obj["y"] as? NSNumber)?.doubleValue
            focusMode = mode
            if let pos { focusPosition = Double(max(0, min(100, pos))) }
            cameraPipeline?.setFocus(mode: mode, positionPercent: pos, x: fx, y: fy)
            switch mode {
            case "near": statusText = "Lấy nét: Cự ly gần"
            case "far": statusText = "Lấy nét: Cự ly xa"
            case "manual": statusText = "Lấy nét tay: \(Int(focusPosition))%"
            case "lock": statusText = "Lấy nét: 🔒 Đã khóa nét (0ms)"
            default: statusText = (fx != nil) ? "Lấy nét tức thì tại điểm chạm" : "Lấy nét: Tự động tức thì"
            }
        case "FLASH":
            let enabled = (obj["enabled"] as? Bool) ?? false
            cameraPipeline?.setTorch(enabled: enabled)
            statusText = enabled ? "Đèn flash: Bật" : "Đèn flash: Tắt"
        case "CAMERA":
            if let facing = obj["facing"] as? String {
                cameraPosition = (facing == "front") ? .front : .back
                cameraPipeline?.switchPosition(cameraPosition)
                statusText = cameraPosition == .front ? "Đã chuyển Camera Trước" : "Đã chuyển Camera Sau"
            }
        default:
            break
        }
    }
}

extension SessionStore: RoomDelegate {
    nonisolated func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String) {
        guard topic.hasPrefix("otg.") else { return }
        Task { @MainActor in
            if self.role == "publisher" {
                self.handleIncomingPublisherCommand(data)
            }
        }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in
            if self.role != "publisher" {
                if let vt = publication.track as? VideoTrack {
                    self.remoteVideoTrack = vt
                } else if let at = publication.track as? RemoteAudioTrack {
                    at.volume = self.speakerMuted ? 0.0 : 1.0
                }
            }
        }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in
            if self.role != "publisher", let vt = publication.track as? VideoTrack, self.remoteVideoTrack?.sid == vt.sid {
                self.remoteVideoTrack = nil
            }
        }
    }

    nonisolated func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor in
            if self.role == "publisher" {
                self.evaluatePublisherStandby()
            } else {
                self.attachExistingRemoteVideo(room)
            }
        }
    }

    nonisolated func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        Task { @MainActor in
            if self.role == "publisher" {
                self.evaluatePublisherStandby()
            }
        }
    }

    nonisolated func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor in
            guard self.room === room else { return }
            self.cameraPipeline?.stop()
            self.cameraPipeline = nil
            self.remoteVideoTrack = nil
            self.running = false
            self.standbyPaused = false
            if self.role == "publisher" && !self.userStoppedManually {
                self.schedulePublisherAutoReconnect(delaySeconds: 4)
            } else {
                self.statusText = "Kết nối luồng trực tiếp đã ngắt"
            }
        }
    }
}
