import LiveKit
import SwiftUI

struct ViewerView: View {
    @EnvironmentObject var store: SessionStore
    @State private var showSettings = false
    @State private var showFullscreen = false
    @State private var fullscreenFill = false
    @State private var channelQuery = ""

    private var filteredAdminAccounts: [AdminAccountItem] {
        let q = channelQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return store.adminAccounts }
        return store.adminAccounts.filter { acc in
            acc.username.lowercased().contains(q)
                || (acc.activeSession?.deviceName ?? "").lowercased().contains(q)
                || (acc.publisherDeviceName ?? "").lowercased().contains(q)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            ZStack {
                LVTheme.screenGradient.ignoresSafeArea()
                if isLandscape {
                    // Xoay ngang: chia 2 cot — Video TO 66% cao 100% ben trai, Dieu khien cuon gon 34% ben phai
                    HStack(spacing: 8) {
                        videoViewport
                            .frame(width: max(220, geo.size.width * 0.65), height: max(180, geo.size.height - 12))
                        ScrollView(showsIndicators: true) {
                            VStack(spacing: 7) {
                                landscapeMiniHeader
                                controlsStack
                            }
                            .padding(.trailing, 4)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .padding(6)
                } else {
                    // Xoay doc: Header + Video ghim tren + Dieu khien & Danh sach kenh cuon muot ben duoi
                    VStack(spacing: 8) {
                        portraitHeader
                        videoViewport
                            .aspectRatio(4.0 / 3.0, contentMode: .fit)
                            .frame(maxHeight: 280)
                        ScrollView(showsIndicators: true) {
                            VStack(spacing: 8) {
                                controlsStack
                            }
                            .padding(.bottom, 12)
                        }
                        .frame(maxHeight: .infinity)
                    }
                    .padding(10)
                }
            }
        }
        .fullScreenCover(isPresented: $showFullscreen) {
            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()
                if let track = store.remoteVideoTrack {
                    SwiftUIVideoView(track, layoutMode: fullscreenFill ? .fill : .fit, renderMode: .auto)
                        .ignoresSafeArea()
                }
                HStack(spacing: 8) {
                    if let tel = store.activePublisherTelemetry, tel.hasData {
                        Text(tel.compactLabel)
                            .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                            .foregroundColor(tel.isDanger ? LVTheme.danger : (tel.isWarn ? LVTheme.warn : LVTheme.success))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.75))
                            .cornerRadius(9)
                    }
                    Spacer()
                    Button(fullscreenFill ? "⛶ Vừa khung" : "⛶ Tràn viền") {
                        fullscreenFill.toggle()
                    }
                    .font(.system(size: 13, weight: .bold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.75))
                    .foregroundColor(.white)
                    .cornerRadius(10)

                    Button("✕ Đóng") { showFullscreen = false }
                        .font(.system(size: 13.5, weight: .bold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.black.opacity(0.75))
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                .padding(14)
            }
            .statusBar(hidden: true)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheetView()
                .environmentObject(store)
        }
    }

    private var portraitHeader: some View {
        HStack(spacing: 8) {
            LVBrandMark(size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.username.isEmpty ? "LiveView" : store.username)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundColor(LVTheme.textPrimary)
                    .lineLimit(1)
                Text(store.statusText)
                    .font(.system(size: 11.5))
                    .foregroundColor(LVTheme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            LVStatusPill(
                text: store.running ? "TRỰC TUYẾN" : "ĐANG CHỜ",
                tone: store.running ? .live : .warn
            )
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 15))
                    .foregroundColor(LVTheme.textPrimary)
                    .frame(width: 34, height: 34)
                    .background(Color(hex: 0x162940))
                    .cornerRadius(9)
            }
        }
        .padding(9)
        .background(LVTheme.cardBg)
        .cornerRadius(13)
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(LVTheme.cardStroke, lineWidth: 1))
    }

    private var landscapeMiniHeader: some View {
        HStack(spacing: 6) {
            Text(store.statusText)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(LVTheme.textPrimary)
                .lineLimit(1)
            Spacer()
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 14))
                    .foregroundColor(LVTheme.textPrimary)
                    .frame(width: 32, height: 32)
                    .background(Color(hex: 0x162940))
                    .cornerRadius(8)
            }
        }
    }

    private var videoViewport: some View {
        ZStack {
            Color.black
            if let track = store.remoteVideoTrack {
                SwiftUIVideoView(track, layoutMode: .fit, renderMode: .auto)
                    .onTapGesture { showFullscreen = true }
            } else {
                Text("Đang chờ luồng trực tiếp…")
                    .font(.system(size: 13))
                    .foregroundColor(LVTheme.textMuted)
            }

            if store.remoteVideoTrack != nil {
                VStack {
                    HStack {
                        Text("● LIVE")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(hex: 0xBF2C3E, alpha: 0.88))
                            .cornerRadius(7)
                        Spacer()
                        if let tel = store.activePublisherTelemetry, tel.hasData {
                            Text(tel.compactLabel)
                                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                .foregroundColor(tel.isDanger ? LVTheme.danger : (tel.isWarn ? LVTheme.warn : LVTheme.success))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.78))
                                .cornerRadius(7)
                        }
                    }
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            showFullscreen = true
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .padding(7)
                                .background(Color.black.opacity(0.72))
                                .cornerRadius(8)
                        }
                    }
                }
                .padding(8)
            }
        }
        .cornerRadius(13)
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(LVTheme.cardStroke, lineWidth: 1))
    }

    @ViewBuilder
    private var controlsStack: some View {
        // Hang 1: Noi lai + Ngat
        HStack(spacing: 6) {
            Button {
                if !store.activePublisher.isEmpty {
                    Task { await store.connectViewer(publisher: store.activePublisher, isAdmin: store.role == "admin") }
                } else if store.role == "admin" {
                    Task { await store.refreshAdminAccounts() }
                } else {
                    Task { await store.autoConnectViewer() }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 16, weight: .bold))
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(Color(hex: 0x162940))
                    .foregroundColor(LVTheme.textPrimary)
                    .cornerRadius(10)
            }

            Button {
                Task { await store.stopActiveSession(releaseOnServer: false) }
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 15, weight: .bold))
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(LVTheme.dangerBg)
                    .foregroundColor(Color(hex: 0xFF8695))
                    .cornerRadius(10)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.danger.opacity(0.55), lineWidth: 1))
            }
        }

        // Hang 2: 4 nut rung R1, R2, R3, R4 (1..4 nhip)
        HStack(spacing: 5) {
            ForEach(["R1", "R2", "R3", "R4"], id: \.self) { code in
                Button(code) { store.sendCommand(code) }
                    .font(.system(size: 14.5, weight: .bold))
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(LVTheme.primaryGradient)
                    .foregroundColor(.white)
                    .cornerRadius(10)
            }
        }

        // 2 thanh keo 1 dong mong: ☀ Do sang & ◐ Loc hinh
        HStack(spacing: 8) {
            Text("☀").font(.system(size: 14)).foregroundColor(LVTheme.warn).frame(width: 20)
            Slider(value: $store.brightnessLevel, in: -100...100, step: 1)
                .tint(LVTheme.primary)
                .onChange(of: store.brightnessLevel) { newVal in
                    store.queueBrightness(Int(newVal))
                }
            Text(Int(store.brightnessLevel) > 0 ? "+\(Int(store.brightnessLevel))" : "\(Int(store.brightnessLevel))")
                .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                .foregroundColor(Color(hex: 0x8CD2FF))
                .frame(minWidth: 36)
        }
        .padding(.horizontal, 9)
        .frame(height: 34)
        .background(LVTheme.panelBg)
        .cornerRadius(10)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.cardStroke, lineWidth: 1))

        HStack(spacing: 8) {
            Text("◐").font(.system(size: 14)).foregroundColor(Color(hex: 0x7CC4FF)).frame(width: 20)
            Slider(value: $store.filterLevel, in: 0...100, step: 1)
                .tint(LVTheme.primary)
                .onChange(of: store.filterLevel) { newVal in
                    store.queueFilter(Int(newVal))
                }
            Text("\(Int(store.filterLevel))%")
                .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                .foregroundColor(Color(hex: 0x8CD2FF))
                .frame(minWidth: 36)
        }
        .padding(.horizontal, 9)
        .frame(height: 34)
        .background(LVTheme.panelBg)
        .cornerRadius(10)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.cardStroke, lineWidth: 1))

        // Thanh keo 3: Do net hinh anh (◈ 0..100%)
        HStack(spacing: 8) {
            Text("◈").font(.system(size: 13)).foregroundColor(LVTheme.success).frame(width: 20)
            Slider(value: $store.sharpnessLevel, in: 0...100, step: 1)
                .tint(LVTheme.primary)
                .onChange(of: store.sharpnessLevel) { newVal in
                    store.queueSharpness(Int(newVal))
                }
            Text("\(Int(store.sharpnessLevel))%")
                .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                .foregroundColor(Color(hex: 0x8CD2FF))
                .frame(minWidth: 36)
        }
        .padding(.horizontal, 9)
        .frame(height: 34)
        .background(LVTheme.panelBg)
        .cornerRadius(10)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.cardStroke, lineWidth: 1))

        // Che do lay net ong kinh: Auto / Gan / Xa / Tay (+ thanh tieu cu khi chon Tay)
        HStack(spacing: 5) {
            ForEach(["auto", "near", "far", "manual"], id: \.self) { mode in
                Button(Self.focusTitle(mode)) {
                    store.selectViewerFocusMode(mode)
                }
                .font(.system(size: 12, weight: .bold))
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(
                    Group {
                        if store.focusMode == mode { LVTheme.primaryGradient }
                        else { Color(hex: 0x162940) }
                    }
                )
                .foregroundColor(.white)
                .cornerRadius(9)
            }
        }

        // Toc do khung hinh: 30fps HDR / 60fps Muot / 120fps Net cu dong
        HStack(spacing: 5) {
            ForEach([30, 60, 120], id: \.self) { fps in
                Button("\(fps)fps") {
                    store.selectViewerFps(fps)
                }
                .font(.system(size: 12, weight: .bold))
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(
                    Group {
                        if store.targetFps == fps { LVTheme.primaryGradient }
                        else { Color(hex: 0x162940) }
                    }
                )
                .foregroundColor(.white)
                .cornerRadius(9)
            }
        }

        if store.focusMode == "manual" {
            HStack(spacing: 8) {
                Text("◎").font(.system(size: 13)).foregroundColor(Color(hex: 0x8CD2FF)).frame(width: 20)
                Slider(value: $store.focusPosition, in: 0...100, step: 1)
                    .tint(LVTheme.primary)
                    .onChange(of: store.focusPosition) { newVal in
                        store.queueViewerFocusPosition(Int(newVal))
                    }
                Text("\(Int(store.focusPosition))%")
                    .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                    .foregroundColor(Color(hex: 0x8CD2FF))
                    .frame(minWidth: 36)
            }
            .padding(.horizontal, 9)
            .frame(height: 34)
            .background(LVTheme.panelBg)
            .cornerRadius(10)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.cardStroke, lineWidth: 1))
        }

        // Danh sach kenh Admin (co loc nhanh + cuon muot)
        if store.role == "admin" {
            if store.adminAccounts.count > 3 {
                TextField("Lọc nhanh kênh…", text: $channelQuery)
                    .font(.system(size: 13))
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(LVTheme.panelBg)
                    .foregroundColor(LVTheme.textPrimary)
                    .cornerRadius(9)
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(LVTheme.cardStroke, lineWidth: 1))
            }
            LazyVStack(spacing: 7) {
                ForEach(filteredAdminAccounts) { acc in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(acc.username)
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundColor(LVTheme.textPrimary)
                                LVStatusPill(text: acc.online ? "LIVE" : "OFF", tone: acc.online ? .live : .idle)
                            }
                            Text(acc.online
                                 ? (acc.activeSession?.deviceName ?? "Đang phát trực tuyến")
                                 : (acc.publisherDeviceName?.isEmpty == false ? "Đã ghim: \(acc.publisherDeviceName!)" : "Chưa gắn thiết bị"))
                                .font(.system(size: 11))
                                .foregroundColor(LVTheme.textSecondary)
                                .lineLimit(1)
                            if acc.online, let tel = store.telemetryByPublisher[acc.username] ?? acc.activeSession?.telemetry, tel.hasData {
                                Text(tel.compactLabel)
                                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                                    .foregroundColor(tel.isDanger ? LVTheme.danger : (tel.isWarn ? LVTheme.warn : LVTheme.success))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Button(acc.online ? (store.activePublisher == acc.username && store.running ? "● Xem" : "▶ Xem") : (store.adminWantedPublisher == acc.username ? "⏳ Chờ" : "▶ Chờ")) {
                            if acc.online {
                                Task { await store.connectViewer(publisher: acc.username, isAdmin: true) }
                            } else {
                                store.adminWantedPublisher = acc.username
                                store.activePublisher = acc.username
                                store.statusText = "Đã chọn chờ \(acc.username)"
                            }
                        }
                        .font(.system(size: 12, weight: .bold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(acc.online ? LVTheme.primary : Color(hex: 0x162940))
                        .foregroundColor(.white)
                        .cornerRadius(9)
                    }
                    .padding(10)
                    .background(LVTheme.cardBg)
                    .cornerRadius(11)
                    .overlay(RoundedRectangle(cornerRadius: 11).stroke(LVTheme.cardStroke, lineWidth: 1))
                }
            }
        }
    }
    private static func focusTitle(_ mode: String) -> String {
        switch mode {
        case "near": return "Gần"
        case "far": return "Xa"
        case "manual": return "Tay"
        default: return "Auto"
        }
    }
}

struct SettingsSheetView: View {
    @EnvironmentObject var store: SessionStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ZStack {
                LVTheme.screenGradient.ignoresSafeArea()
                VStack(spacing: 12) {
                    Text("\(store.username) · ID: \(KeychainDeviceId.shortId)")
                        .font(.system(size: 13))
                        .foregroundColor(LVTheme.textSecondary)

                    if store.role != "publisher" {
                        Button {
                            store.toggleSpeaker()
                            dismiss()
                        } label: {
                            Label(
                                store.speakerMuted ? "Âm thanh: Đang tắt (bấm bật)" : "Âm thanh: Đang bật (bấm tắt)",
                                systemImage: store.speakerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
                            )
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(store.speakerMuted ? Color(hex: 0x162940) : LVTheme.successBg)
                            .foregroundColor(store.speakerMuted ? LVTheme.textPrimary : LVTheme.success)
                            .cornerRadius(11)
                        }
                    }

                    Button {
                        dismiss()
                        store.logout()
                    } label: {
                        Label("Dừng phiên & Đăng xuất", systemImage: "rectangle.portrait.and.arrow.right")
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(LVTheme.dangerBg)
                            .foregroundColor(Color(hex: 0xFF8695))
                            .cornerRadius(11)
                    }
                    Spacer()
                }
                .padding(16)
            }
            .navigationTitle("Cài đặt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
