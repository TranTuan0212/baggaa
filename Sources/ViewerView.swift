import LiveKit
import SwiftUI

struct ViewerView: View {
    @EnvironmentObject var store: SessionStore
    @State private var showSettings = false
    @State private var showFullscreen = false

    var body: some View {
        ZStack {
            LVTheme.screenGradient.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 8) {
                    // 1-line compact header matching Android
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

                    // Full-frame 4:3 Video Card (layoutMode: .fit -> NEVER crops in portrait or landscape!)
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
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .frame(maxHeight: 320)
                    .cornerRadius(13)
                    .overlay(RoundedRectangle(cornerRadius: 13).stroke(LVTheme.cardStroke, lineWidth: 1))

                    // Compact action row: Reconnect + Stop + R1 + R2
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
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(Color(hex: 0x162940))
                                .foregroundColor(LVTheme.textPrimary)
                                .cornerRadius(10)
                        }

                        Button {
                            Task { await store.stopActiveSession(releaseOnServer: false) }
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 15, weight: .bold))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(LVTheme.dangerBg)
                                .foregroundColor(Color(hex: 0xFF8695))
                                .cornerRadius(10)
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.danger.opacity(0.55), lineWidth: 1))
                        }

                        Button("R1") { store.sendCommand("R1") }
                            .font(.system(size: 15, weight: .bold))
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(LVTheme.primaryGradient)
                            .foregroundColor(.white)
                            .cornerRadius(10)

                        Button("R2") { store.sendCommand("R2") }
                            .font(.system(size: 15, weight: .bold))
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(LVTheme.primaryGradient)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }

                    // 2 ultra-slim 1-line sliders matching Android
                    HStack(spacing: 8) {
                        Text("☀").font(.system(size: 14)).foregroundColor(LVTheme.warn).frame(width: 22)
                        Slider(value: $store.brightnessLevel, in: -100...100, step: 1)
                            .tint(LVTheme.primary)
                            .onChange(of: store.brightnessLevel) { newVal in
                                store.queueBrightness(Int(newVal))
                            }
                        Text(Int(store.brightnessLevel) > 0 ? "+\(Int(store.brightnessLevel))" : "\(Int(store.brightnessLevel))")
                            .font(.system(size: 12, weight: .bold).monospacedDigit())
                            .foregroundColor(Color(hex: 0x8CD2FF))
                            .frame(minWidth: 40)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(LVTheme.panelBg)
                    .cornerRadius(10)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.cardStroke, lineWidth: 1))

                    HStack(spacing: 8) {
                        Text("◐").font(.system(size: 14)).foregroundColor(Color(hex: 0x7CC4FF)).frame(width: 22)
                        Slider(value: $store.filterLevel, in: 0...100, step: 1)
                            .tint(LVTheme.primary)
                            .onChange(of: store.filterLevel) { newVal in
                                store.queueFilter(Int(newVal))
                            }
                        Text("\(Int(store.filterLevel))%")
                            .font(.system(size: 12, weight: .bold).monospacedDigit())
                            .foregroundColor(Color(hex: 0x8CD2FF))
                            .frame(minWidth: 40)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(LVTheme.panelBg)
                    .cornerRadius(10)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.cardStroke, lineWidth: 1))

                    // Admin all-accounts channel list
                    if store.role == "admin" {
                        VStack(spacing: 8) {
                            ForEach(store.adminAccounts) { acc in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(acc.username)
                                                .font(.system(size: 14.5, weight: .bold))
                                                .foregroundColor(LVTheme.textPrimary)
                                            LVStatusPill(text: acc.online ? "LIVE" : "NGOẠI TUYẾN", tone: acc.online ? .live : .idle)
                                        }
                                        Text(acc.online
                                             ? (acc.activeSession?.deviceName ?? "Đang phát trực tuyến")
                                             : (acc.publisherDeviceName?.isEmpty == false ? "Đã ghim: \(acc.publisherDeviceName!)" : "Chưa gắn thiết bị"))
                                            .font(.system(size: 11.5))
                                            .foregroundColor(LVTheme.textSecondary)
                                    }
                                    Spacer()
                                    Button(acc.online ? (store.activePublisher == acc.username && store.running ? "● Đang xem" : "▶ Xem") : (store.adminWantedPublisher == acc.username ? "⏳ Chờ" : "▶ Chờ")) {
                                        if acc.online {
                                            Task { await store.connectViewer(publisher: acc.username, isAdmin: true) }
                                        } else {
                                            store.adminWantedPublisher = acc.username
                                            store.activePublisher = acc.username
                                            store.statusText = "Đã chọn chờ \(acc.username)"
                                        }
                                    }
                                    .font(.system(size: 12, weight: .bold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(acc.online ? LVTheme.primary : Color(hex: 0x162940))
                                    .foregroundColor(.white)
                                    .cornerRadius(9)
                                }
                                .padding(11)
                                .background(LVTheme.cardBg)
                                .cornerRadius(12)
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(LVTheme.cardStroke, lineWidth: 1))
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .fullScreenCover(isPresented: $showFullscreen) {
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                if let track = store.remoteVideoTrack {
                    SwiftUIVideoView(track, layoutMode: .fit, renderMode: .auto)
                        .ignoresSafeArea()
                }
                Button("✕ Đóng") { showFullscreen = false }
                    .font(.system(size: 13.5, weight: .bold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.75))
                    .foregroundColor(.white)
                    .cornerRadius(10)
                    .padding(16)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheetView()
                .environmentObject(store)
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
