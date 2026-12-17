import SwiftUI

struct PublisherView: View {
    @EnvironmentObject var store: SessionStore
    @State private var showSettings = false

    var body: some View {
        ZStack {
            LVTheme.screenGradient.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 12) {
                    // Compact single-row header
                    HStack(spacing: 10) {
                        LVBrandMark(size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.username.isEmpty ? "LiveView" : store.username)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(LVTheme.textPrimary)
                                .lineLimit(1)
                            Text(store.statusText)
                                .font(.system(size: 11.5))
                                .foregroundColor(LVTheme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        LVStatusPill(
                            text: store.running ? (store.standbyPaused ? "CHỜ MÁT" : "ĐANG PHÁT") : "ĐÃ DỪNG",
                            tone: store.running ? (store.thermalIsWarn ? .warn : .live) : .idle
                        )
                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 15))
                                .foregroundColor(LVTheme.textPrimary)
                                .frame(width: 36, height: 36)
                                .background(Color(hex: 0x162940))
                                .cornerRadius(10)
                        }
                    }
                    .padding(10)
                    .background(LVTheme.cardBg)
                    .cornerRadius(14)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(LVTheme.cardStroke, lineWidth: 1))

                    // Telemetry card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("TRẠNG THÁI KÊNH PHÁT")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(LVTheme.textMuted)
                            .tracking(0.8)

                        HStack(spacing: 8) {
                            metricChip(label: "Pin", value: store.batteryPercent >= 0 ? "\(store.batteryPercent)%" : "--%", tint: LVTheme.textPrimary)
                            metricChip(label: "Nhiệt máy", value: store.thermalLabel, tint: store.thermalIsWarn ? LVTheme.warn : LVTheme.success)
                            metricChip(label: "Âm thanh", value: store.running ? "Đang bật" : "Chờ bật", tint: LVTheme.primary)
                        }

                        Text("Chế độ mát máy & chạy nền: tự nghỉ camera sau 8s khi 0 người xem và bật lại tức thì khi có người vào. Bấm Màn hình tối để hạ độ sáng 1% hoặc thoát ra màn hình chính (vẫn giữ âm thanh chạy nền).")
                            .font(.system(size: 12))
                            .foregroundColor(LVTheme.textSecondary)
                    }
                    .padding(14)
                    .background(LVTheme.cardBg)
                    .cornerRadius(14)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(LVTheme.cardStroke, lineWidth: 1))

                    // Actions card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("ĐIỀU KHIỂN PHIÊN PHÁT")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(LVTheme.textMuted)
                            .tracking(0.8)

                        Button {
                            store.enableDimScreen()
                        } label: {
                            Label("Màn hình tối (Tiết kiệm pin & mát máy)", systemImage: "moon.fill")
                                .font(.system(size: 14, weight: .bold))
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .background(LVTheme.primaryGradient)
                                .foregroundColor(.white)
                                .cornerRadius(12)
                        }

                        HStack(spacing: 8) {
                            Button {
                                store.switchPublisherCamera()
                            } label: {
                                Label(store.cameraPosition == .back ? "Cam Sau" : "Cam Trước", systemImage: "arrow.triangle.2.circlepath.camera")
                                    .font(.system(size: 13, weight: .bold))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(Color(hex: 0x162940))
                                    .foregroundColor(LVTheme.textPrimary)
                                    .cornerRadius(11)
                            }
                            Button {
                                Task { await store.startPublisher() }
                            } label: {
                                Label("Kết nối lại", systemImage: "arrow.clockwise")
                                    .font(.system(size: 13, weight: .bold))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(Color(hex: 0x162940))
                                    .foregroundColor(LVTheme.textPrimary)
                                    .cornerRadius(11)
                            }
                        }

                        Button {
                            Task { await store.stopActiveSession(releaseOnServer: true) }
                        } label: {
                            Text("■ Dừng phát")
                                .font(.system(size: 14, weight: .bold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(LVTheme.dangerBg)
                                .foregroundColor(Color(hex: 0xFF8695))
                                .cornerRadius(11)
                                .overlay(RoundedRectangle(cornerRadius: 11).stroke(LVTheme.danger.opacity(0.6), lineWidth: 1))
                        }
                    }
                    .padding(14)
                    .background(LVTheme.cardBg)
                    .cornerRadius(14)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(LVTheme.cardStroke, lineWidth: 1))
                }
                .padding(12)
            }

            if store.showDimOverlay {
                Color.black
                    .ignoresSafeArea()
                    .overlay(
                        VStack(spacing: 8) {
                            Text("LiveView đang phát trực tiếp ở chế độ tiết kiệm pin")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(Color(white: 0.25))
                                .multilineTextAlignment(.center)
                            Text("Chạm đúp vào màn hình để mở lại\nhoặc bấm nút nguồn / thoát về màn hình chính")
                                .font(.system(size: 12))
                                .foregroundColor(Color(white: 0.20))
                                .multilineTextAlignment(.center)
                        }
                        .padding(24)
                    )
                    .onTapGesture(count: 2) {
                        store.disableDimScreen()
                    }
                    .statusBar(hidden: true)
            }
        }
        .onDisappear {
            store.disableDimScreen()
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheetView()
                .environmentObject(store)
        }
    }

    private func metricChip(label: String, value: String, tint: Color) -> some View {
        VStack(spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(LVTheme.textMuted)
            Text(value)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(tint)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(LVTheme.panelBg)
        .cornerRadius(10)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(LVTheme.cardStroke, lineWidth: 1))
    }
}
