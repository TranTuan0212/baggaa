import Foundation

struct ServerAPIError: LocalizedError {
    let code: String
    var errorDescription: String? { ServerApi.friendlyError(code) }
}

struct LoginResponse: Decodable {
    let accessToken: String
    let role: String
    let expiresAt: Double?
    let serverTime: Double?
}

struct MeResponse: Decodable {
    let username: String
    let role: String
    let expiresAt: Double?
    let serverTime: Double?
}

struct SwitchRoleResponse: Decodable {
    let accessToken: String
    let role: String
}

struct PublisherClaimResponse: Decodable {
    let sessionId: String
    let room: String
    let url: String
    let token: String
    let heartbeatIntervalMs: Int?
    let expiresAt: Double?
    let serverTime: Double?
}

struct HeartbeatResponse: Decodable {
    let status: String?
    let expiresAt: Double?
    let serverTime: Double?
}

struct ViewerJoinResponse: Decodable {
    let sessionId: String
    let publisher: String
    let room: String
    let url: String
    let token: String
    let expiresAt: Double?
    let serverTime: Double?
}

struct PublisherTelemetry: Decodable, Equatable {
    let batteryPercent: Int?
    let batteryTempC: Double?
    let charging: Bool?
    let thermalLabel: String?

    var hasData: Bool {
        (batteryPercent != nil && (0...100).contains(batteryPercent!))
            || ((batteryTempC ?? 0) > 0)
            || (!(thermalLabel ?? "").isEmpty)
    }

    var compactLabel: String {
        var parts: [String] = []
        if let pct = batteryPercent, (0...100).contains(pct) {
            parts.append("\(charging == true ? "⚡" : "🔋") \(pct)%")
        }
        if let temp = batteryTempC, temp > 0 {
            parts.append(String(format: "🌡 %.1f°C", temp))
        } else if let lbl = thermalLabel, !lbl.isEmpty {
            parts.append("🌡 \(lbl)")
        }
        return parts.joined(separator: " · ")
    }

    var isDanger: Bool {
        (batteryPercent ?? 100) <= 15 || (batteryTempC ?? 0) >= 44.0
    }

    var isWarn: Bool {
        !isDanger && (
            (batteryPercent ?? 100) <= 25
                || (batteryTempC ?? 0) >= 38.5
                || (thermalLabel ?? "").localizedCaseInsensitiveContains("nóng")
                || (thermalLabel ?? "").localizedCaseInsensitiveContains("nhiệt")
        )
    }
}

struct LiveSessionItem: Decodable, Identifiable {
    let publisher: String
    let sessionId: String
    let deviceId: String?
    let deviceName: String?
    let telemetry: PublisherTelemetry?
    var id: String { publisher }
}

struct SessionsResponse: Decodable {
    let sessions: [LiveSessionItem]
}

struct AdminActiveSession: Decodable {
    let sessionId: String?
    let deviceId: String?
    let deviceName: String?
    let telemetry: PublisherTelemetry?
}

struct AdminAccountItem: Decodable, Identifiable {
    let username: String
    let roles: [String]
    let online: Bool
    let publisherDeviceId: String?
    let publisherDeviceName: String?
    let activeSession: AdminActiveSession?
    var id: String { username }
}

struct AdminUsersResponse: Decodable {
    let users: [AdminAccountItem]
}

enum ServerApi {
    private static var baseURL: String { LVTheme.fixedServerAPI }

    static func isTerminalAuthCode(_ code: String) -> Bool {
        let terms = [
            "ACCOUNT_EXPIRED", "DEVICE_UNBOUND", "DEVICE_SLOT_FULL",
            "ACCOUNT_REVOKED", "SESSION_REVOKED", "INVALID_APP_SIGNATURE", "UNAUTHORIZED"
        ]
        return terms.contains { code.contains($0) }
    }

    static func friendlyError(_ code: String) -> String {
        if code.contains("INVALID_CREDENTIALS") { return "Sai tên đăng nhập hoặc mật khẩu" }
        if code.contains("ACCOUNT_EXPIRED") { return "Tài khoản đã hết hạn sử dụng" }
        if code.contains("DEVICE_UNBOUND") { return "Thiết bị đã bị quản trị viên gỡ — vui lòng đăng nhập lại" }
        if code.contains("SESSION_REVOKED") { return "Phiên đăng nhập đã bị thu hồi — vui lòng đăng nhập lại" }
        if code.contains("ACCOUNT_REVOKED") { return "Tài khoản đã bị khóa hoặc đã bị xóa" }
        if code.contains("PUBLISHER_LOCKED_TO_OTHER_DEVICE") { return "Slot phát đang ghim cho thiết bị khác" }
        if code.contains("DEVICE_KEY_REQUIRED") { return "Cần nhập mã bảo vệ phòng xem" }
        if code.contains("INVALID_APP_SIGNATURE") { return "Phiên bản ứng dụng không hợp lệ hoặc sai chữ ký bảo mật" }
        if code.contains("NO_PUBLISHER") { return "Kênh phát hiện chưa trực tuyến" }
        if code.contains("UNAUTHORIZED") { return "Phiên đăng nhập đã hết hạn" }
        return code
    }

    private static func makeRequest(path: String, method: String = "POST", token: String? = nil, body: [String: Any]? = nil) throws -> URLRequest {
        guard !AppSecurityGuard.isTampered else {
            throw ServerAPIError(code: "INVALID_APP_SIGNATURE")
        }
        guard let url = URL(string: baseURL + path) else {
            throw ServerAPIError(code: "INVALID_URL")
        }
        var bodyData: Data? = nil
        if let body {
            bodyData = try JSONSerialization.data(withJSONObject: body)
        }
        let devId = KeychainDeviceId.deviceId
        let signed = AppSecurityGuard.signRequest(method: method, path: path, deviceId: devId, body: bodyData)

        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        req.setValue(devId, forHTTPHeaderField: "X-Device-Id")
        req.setValue(KeychainDeviceId.deviceModel, forHTTPHeaderField: "X-Device-Model")
        if !signed.sig.isEmpty {
            req.setValue(signed.ts, forHTTPHeaderField: "X-App-Ts")
            req.setValue(signed.nonce, forHTTPHeaderField: "X-App-Nonce")
            req.setValue(signed.sig, forHTTPHeaderField: "X-App-Sig")
        }
        if let token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let bodyData {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
        }
        return req
    }

    private static func performRaw(
        path: String,
        method: String = "POST",
        token: String? = nil,
        body: [String: Any]? = nil,
        allowClockRetry: Bool = true
    ) async throws -> Data {
        let req = try makeRequest(path: path, method: method, token: token, body: body)
        let (data, response) = try await AppSecurityGuard.pinnedSession.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let srvTime = (obj["serverTime"] as? NSNumber)?.int64Value, srvTime > 0 {
            AppSecurityGuard.syncServerClock(srvTime)
            if status == 403 && allowClockRetry && (obj["reason"] as? String) == "CLOCK_SKEW" {
                return try await performRaw(path: path, method: method, token: token, body: body, allowClockRetry: false)
            }
        }
        if !(200...299).contains(status) {
            if let err = obj["error"] as? String, !err.isEmpty {
                throw ServerAPIError(code: err)
            }
            throw ServerAPIError(code: "HTTP_\(status)")
        }
        return data
    }

    private static func perform<T: Decodable>(
        path: String,
        method: String = "POST",
        token: String? = nil,
        body: [String: Any]? = nil,
        as type: T.Type
    ) async throws -> T {
        let data = try await performRaw(path: path, method: method, token: token, body: body)
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func login(username: String, password: String) async throws -> LoginResponse {
        try await perform(path: "/v1/auth/login", body: ["username": username, "password": password], as: LoginResponse.self)
    }

    static func me(token: String) async throws -> MeResponse {
        try await perform(path: "/v1/auth/me", method: "GET", token: token, as: MeResponse.self)
    }

    static func switchRole(token: String, role: String) async throws -> SwitchRoleResponse {
        try await perform(path: "/v1/auth/switch-role", token: token, body: ["role": role], as: SwitchRoleResponse.self)
    }

    static func claimPublisher(
        token: String,
        deviceKey: String,
        batteryPercent: Int = -1,
        charging: Bool? = nil,
        thermalLabel: String = ""
    ) async throws -> PublisherClaimResponse {
        var body: [String: Any] = ["deviceKey": deviceKey]
        if (0...100).contains(batteryPercent) { body["batteryPercent"] = batteryPercent }
        if let charging { body["charging"] = charging }
        if !thermalLabel.isEmpty { body["thermalLabel"] = thermalLabel }
        return try await perform(path: "/v1/publisher/claim", token: token, body: body, as: PublisherClaimResponse.self)
    }

    static func heartbeat(
        token: String,
        sessionId: String,
        batteryPercent: Int = -1,
        charging: Bool? = nil,
        thermalLabel: String = ""
    ) async throws -> HeartbeatResponse {
        var body: [String: Any] = ["sessionId": sessionId]
        if (0...100).contains(batteryPercent) { body["batteryPercent"] = batteryPercent }
        if let charging { body["charging"] = charging }
        if !thermalLabel.isEmpty { body["thermalLabel"] = thermalLabel }
        return try await perform(path: "/v1/publisher/heartbeat", token: token, body: body, as: HeartbeatResponse.self)
    }

    static func releasePublisher(token: String, sessionId: String) async {
        _ = try? await performRaw(path: "/v1/publisher/claim", method: "DELETE", token: token, body: ["sessionId": sessionId])
    }

    static func listSessions(token: String) async throws -> [LiveSessionItem] {
        try await perform(path: "/v1/session", method: "GET", token: token, as: SessionsResponse.self).sessions
    }

    static func listAdminUsers(token: String) async throws -> [AdminAccountItem] {
        try await perform(path: "/v1/admin/users", method: "GET", token: token, as: AdminUsersResponse.self).users
    }

    static func joinViewer(token: String, publisher: String, deviceKey: String = "") async throws -> ViewerJoinResponse {
        try await perform(path: "/v1/viewer/join", token: token, body: ["publisher": publisher, "deviceKey": deviceKey], as: ViewerJoinResponse.self)
    }

    static func sendControl(token: String, publisher: String, type: String, isAdmin: Bool, details: [String: Any] = [:]) async throws {
        var payload = details
        payload["publisher"] = publisher
        payload["type"] = type
        _ = try await performRaw(path: isAdmin ? "/v1/admin/command" : "/v1/control", token: token, body: payload)
    }

    static func listenEvents(
        token: String,
        onEvent: @escaping @Sendable (String, Data) -> Void
    ) async throws {
        var req = try makeRequest(path: "/v1/events", method: "GET", token: token)
        req.timeoutInterval = 60
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (bytes, response) = try await AppSecurityGuard.pinnedSession.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200...299).contains(status) {
            throw ServerAPIError(code: status == 401 ? "UNAUTHORIZED" : "HTTP_\(status)")
        }
        var currentEvent = "message"
        var dataLines: [String] = []
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            if line.hasPrefix(":") { continue }
            if line.hasPrefix("event:") {
                currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                dataLines.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
            } else if line.isEmpty && !dataLines.isEmpty {
                let raw = dataLines.joined(separator: "\n")
                onEvent(currentEvent, Data(raw.utf8))
                currentEvent = "message"
                dataLines.removeAll(keepingCapacity: true)
            }
        }
    }
}
