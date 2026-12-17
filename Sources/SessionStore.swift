import AVFoundation
import AudioToolbox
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
    @Published var thermalIsWarn = false
    @Published var cameraPosition: AVCaptureDevice.Position = .back
    @Published var usingExternalCamera = false
    @Published var showDimOverlay = false
    private var savedScreenBrightness: CGFloat?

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
    @Published var filterLevel: Double = 45

    private var token = ""
    private var publisherSessionId = ""
    private var handledCommandIds = Set<String>()
    private var room: Room?
    private var heartbeatTask: Task<Void, Never>?
    private var sseTask: Task<Void, Never>?
    private var standbyTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var sliderTask: Task<Void, Never>?

    private let defaults = UserDefaults.standard
    private let kToken = "lv_ios_token"
    private let kUser = "lv_ios_user"
    private let kRole = "lv_ios_role"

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
    }

    func updateDeviceTelemetry() {
        let lvl = UIDevice.current.batteryLevel
        batteryPercent = lvl >= 0 ? Int(round(lvl * 100)) : -1
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:
            thermalLabel = "Mát"
            thermalIsWarn = false
        case .fair:
            thermalLabel = "Ấm nhẹ"
            thermalIsWarn = false
        case .serious:
            thermalLabel = "Đang nóng"
            thermalIsWarn = true
        case .critical:
            thermalLabel = "Quá nhiệt"
            thermalIsWarn = true
        @unknown default:
            thermalLabel = "Ổn định"
            thermalIsWarn = false
        }
    }

    // Kiem tra online bat buoc moi lan mo app / quay lai foreground (KHONG tin cache local).
    func restoreSessionOnline() async {
        guard let savedToken = defaults.string(forKey: kToken), !savedToken.isEmpty else { return }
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
            defaults.set(token, forKey: kToken)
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
        Task {
            await stopActiveSession(releaseOnServer: true)
            forceLogout(message: "")
        }
    }

    private func forceLogout(message: String) {
        sseTask?.cancel(); sseTask = nil
        pollTask?.cancel(); pollTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        standbyTask?.cancel(); standbyTask = nil
        Task { await disconnectRoomOnly() }
        defaults.removeObject(forKey: kToken)
        defaults.removeObject(forKey: kUser)
        defaults.removeObject(forKey: kRole)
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

    // MARK: - Publisher (Bản Thu iOS)

    func enableDimScreen() {
        if savedScreenBrightness == nil {
            savedScreenBrightness = UIScreen.main.brightness
        }
        UIScreen.main.brightness = 0.01
        showDimOverlay = true
    }

    func disableDimScreen() {
        showDimOverlay = false
        if let prev = savedScreenBrightness {
            UIScreen.main.brightness = prev
            savedScreenBrightness = nil
        }
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if showDimOverlay {
                UIScreen.main.brightness = 0.01
            }
            Task { await verifyOnlineOnForeground() }
        case .background:
            // Khoi phuc do sang he thong khi thoat ra man hinh chinh, NHUNG giu nguyen phien phat/thu am chay nen!
            if let prev = savedScreenBrightness {
                UIScreen.main.brightness = prev
            }
            if running {
                configureAudioSession(isPublisher: role == "publisher")
            }
        default:
            break
        }
    }

    func startPublisher() async {
        await stopActiveSession(releaseOnServer: true)
        guard !token.isEmpty else { return }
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
            let roomOptions = RoomOptions(
                defaultCameraCaptureOptions: makeCameraOptions(),
                defaultAudioCaptureOptions: AudioCaptureOptions(
                    echoCancellation: false,
                    noiseSuppression: false,
                    autoGainControl: true
                ),
                defaultVideoPublishOptions: VideoPublishOptions(
                    encoding: VideoEncoding(maxBitrate: 420_000, maxFps: 15),
                    simulcast: false,
                    preferredCodec: .h264
                ),
                defaultAudioPublishOptions: AudioPublishOptions(dtx: false),
                suspendLocalVideoTracksInBackground: false
            )
            try await liveRoom.connect(url: claim.url, token: claim.token, roomOptions: roomOptions)
            _ = try await liveRoom.localParticipant.setMicrophone(enabled: true)
            _ = try await liveRoom.localParticipant.setCamera(
                enabled: true,
                captureOptions: makeCameraOptions(),
                publishOptions: VideoPublishOptions(
                    encoding: VideoEncoding(maxBitrate: 420_000, maxFps: 15),
                    simulcast: false,
                    preferredCodec: .h264
                )
            )
            running = true
            standbyPaused = false
            statusText = usingExternalCamera ? "Đang phát trực tiếp (Camera ngoài) · Âm thanh BẬT" : "Đang phát trực tiếp · Âm thanh BẬT"
            startPublisherHeartbeat(intervalMs: claim.heartbeatIntervalMs ?? 5000)
            evaluatePublisherStandby()
        } catch let err as ServerAPIError {
            if err.code.contains("SLOT_OCCUPIED") || err.code.contains("PUBLISHER_LOCKED_TO_OTHER_DEVICE") {
                if let switched = try? await ServerApi.switchRole(token: token, role: "viewer") {
                    token = switched.accessToken
                    role = "viewer"
                    defaults.set(token, forKey: kToken)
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
            running = false
            statusText = "Không thể phát: \(ServerApi.friendlyError(err.code))"
        } catch {
            running = false
            statusText = "Lỗi phát trực tiếp: \(error.localizedDescription)"
        }
    }

    func switchPublisherCamera() {
        cameraPosition = (cameraPosition == .back) ? .front : .back
        guard running, let liveRoom = room else { return }
        Task {
            _ = try? await liveRoom.localParticipant.setCamera(
                enabled: true,
                captureOptions: makeCameraOptions(),
                publishOptions: VideoPublishOptions(
                    encoding: VideoEncoding(maxBitrate: 420_000, maxFps: 15),
                    simulcast: false,
                    preferredCodec: .h264
                )
            )
        }
    }

    private func makeCameraOptions() -> CameraCaptureOptions {
        let isHot = ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical
        let dims = isHot ? Dimensions(width: 320, height: 240) : Dimensions(width: 640, height: 480)
        let fps = isHot ? 8 : 15

        // Tu dong uu tien camera USB-C ngoai tren iPadOS 17+ neu co cam.
        if #available(iOS 17.0, *) {
            let extDiscovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.external],
                mediaType: .video,
                position: .unspecified
            )
            if let externalCam = extDiscovery.devices.first {
                usingExternalCamera = true
                return CameraCaptureOptions(device: externalCam, dimensions: dims, fps: fps)
            }
        }
        usingExternalCamera = false
        return CameraCaptureOptions(position: cameraPosition, dimensions: dims, fps: fps)
    }

    private func evaluatePublisherStandby() {
        guard role == "publisher", running, let liveRoom = room else { return }
        let viewerCount = liveRoom.remoteParticipants.count
        if viewerCount > 0 {
            standbyTask?.cancel(); standbyTask = nil
            if standbyPaused {
                standbyPaused = false
                Task {
                    _ = try? await liveRoom.localParticipant.setCamera(
                        enabled: true,
                        captureOptions: makeCameraOptions(),
                        publishOptions: VideoPublishOptions(
                            encoding: VideoEncoding(maxBitrate: 420_000, maxFps: 15),
                            simulcast: false,
                            preferredCodec: .h264
                        )
                    )
                }
            }
            statusText = "Đang phát trực tiếp (\(viewerCount) người đang xem)"
        } else {
            guard standbyTask == nil else { return }
            standbyTask = Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if Task.isCancelled { return }
                guard role == "publisher", running, let curRoom = room, curRoom === liveRoom, curRoom.remoteParticipants.isEmpty else { return }
                standbyPaused = true
                _ = try? await curRoom.localParticipant.setCamera(enabled: false)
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
        sliderTask?.cancel()
        sliderTask = Task {
            try? await Task.sleep(nanoseconds: 70_000_000)
            if !Task.isCancelled { sendCommand("SET_BRIGHTNESS", details: ["brightness": level]) }
        }
    }

    func queueFilter(_ pct: Int) {
        sliderTask?.cancel()
        sliderTask = Task {
            try? await Task.sleep(nanoseconds: 70_000_000)
            if !Task.isCancelled { sendCommand("SET_IR_LEVEL", details: ["level": pct]) }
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
        if let active = room {
            await active.disconnect()
            room = nil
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
        let session = AVAudioSession.sharedInstance()
        do {
            if isPublisher {
                try session.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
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

    private func triggerVibrationPulses(count: Int) {
        let clamped = max(1, min(4, count))
        Task {
            for idx in 0..<clamped {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                if idx + 1 < clamped {
                    try? await Task.sleep(nanoseconds: 260_000_000)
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
            triggerVibrationPulses(count: 1)
            statusText = "Đã nhận R1 (1 nhịp)"
        case "R2":
            triggerVibrationPulses(count: 2)
            statusText = "Đã nhận R2 (2 nhịp)"
        case "R3":
            triggerVibrationPulses(count: 3)
            statusText = "Đã nhận R3 (3 nhịp)"
        case "R4":
            triggerVibrationPulses(count: 4)
            statusText = "Đã nhận R4 (4 nhịp)"
        case "SET_BRIGHTNESS":
            let level = (obj["brightness"] as? Int) ?? 0
            applyCameraExposureBias(level)
            statusText = "Độ sáng khung hình: \(level)"
        case "SET_IR_LEVEL":
            let level = (obj["level"] as? Int) ?? 0
            statusText = "Bộ lọc hình ảnh: \(level)%"
        default:
            break
        }
    }

    private func applyCameraExposureBias(_ level: Int) {
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: cameraPosition) else { return }
        let clamped = Float(max(-100, min(100, level))) / 100.0
        let bias = clamped >= 0
            ? clamped * min(dev.maxExposureTargetBias, 2.0)
            : clamped * abs(max(dev.minExposureTargetBias, -2.0))
        do {
            try dev.lockForConfiguration()
            dev.setExposureTargetBias(bias, completionHandler: nil)
            dev.unlockForConfiguration()
        } catch {}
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
            self.remoteVideoTrack = nil
            self.running = false
            self.statusText = "Kết nối luồng trực tiếp đã ngắt"
        }
    }
}
