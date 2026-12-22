import SwiftUI
import UIKit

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

                        Text("Phát góc rộng 4:3 đầy khung @ 60fps mượt như camera gốc (tự nghỉ camera sau 8s khi 0 người xem để mát máy). Màn hình đen 100%: không chữ, ẩn thanh Home và không chạm thoát được; khi vuốt ra Home hoặc bấm nút khóa máy, màn hình tự sáng lại, tự đăng xuất tài khoản và thoát hẳn app.")
                            .font(.system(size: 12))
                            .foregroundColor(LVTheme.textSecondary)
                    }
                    .padding(14)
                    .background(LVTheme.cardBg)
                    .cornerRadius(14)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(LVTheme.cardStroke, lineWidth: 1))

                    if !store.permissionDeniedMessage.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(store.permissionDeniedMessage)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(Color(hex: 0xFF99A6))
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Label("Mở Cài đặt iOS để cấp quyền", systemImage: "gear")
                                    .font(.system(size: 13, weight: .bold))
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .background(LVTheme.primaryGradient)
                                    .foregroundColor(.white)
                                    .cornerRadius(10)
                            }
                        }
                        .padding(12)
                        .background(LVTheme.dangerBg)
                        .cornerRadius(12)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(LVTheme.danger.opacity(0.6), lineWidth: 1))
                    }

                    // Actions card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("ĐIỀU KHIỂN PHIÊN PHÁT")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(LVTheme.textMuted)
                            .tracking(0.8)

                        Button {
                            store.enableDimScreen()
                        } label: {
                            Label("Màn hình đen (Ẩn thanh Home & khóa chạm)", systemImage: "moon.fill")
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
                            store.stopPublisherManually()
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

                    // Lay net & Do net (chinh tai cho hoac dieu khien tu xa qua Web/App Xem)
                    VStack(alignment: .leading, spacing: 9) {
                        Text("LẤY NÉT & ĐỘ NÉT HÌNH ẢNH")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(LVTheme.textMuted)
                            .tracking(0.8)

                        HStack(spacing: 6) {
                            ForEach(["auto", "near", "far", "manual"], id: \.self) { mode in
                                Button(Self.focusTitle(mode)) {
                                    store.applyLocalPublisherFocus(mode: mode)
                                }
                                .font(.system(size: 12.5, weight: .bold))
                                .frame(maxWidth: .infinity, minHeight: 34)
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

                        if store.focusMode == "manual" {
                            HStack(spacing: 8) {
                                Text("◎").font(.system(size: 13)).foregroundColor(Color(hex: 0x8CD2FF)).frame(width: 20)
                                Slider(value: $store.focusPosition, in: 0...100, step: 1)
                                    .tint(LVTheme.primary)
                                    .onChange(of: store.focusPosition) { newVal in
                                        store.applyLocalPublisherFocus(mode: "manual", positionPercent: Int(newVal))
                                    }
                                Text("\(Int(store.focusPosition))%")
                                    .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                                    .foregroundColor(Color(hex: 0x8CD2FF))
                                    .frame(minWidth: 36)
                            }
                        }

                        HStack(spacing: 8) {
                            Text("◈").font(.system(size: 13)).foregroundColor(LVTheme.success).frame(width: 20)
                            Slider(value: $store.sharpnessLevel, in: 0...100, step: 1)
                                .tint(LVTheme.primary)
                                .onChange(of: store.sharpnessLevel) { newVal in
                                    store.applyLocalPublisherSharpness(Int(newVal))
                                }
                            Text("\(Int(store.sharpnessLevel))%")
                                .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                                .foregroundColor(Color(hex: 0x8CD2FF))
                                .frame(minWidth: 36)
                        }

                        HStack(spacing: 6) {
                            ForEach([30, 60, 120], id: \.self) { fps in
                                Button("\(fps)fps") {
                                    store.applyLocalPublisherFps(fps)
                                }
                                .font(.system(size: 12.5, weight: .bold))
                                .frame(maxWidth: .infinity, minHeight: 34)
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
                    }
                    .padding(14)
                    .background(LVTheme.cardBg)
                    .cornerRadius(14)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(LVTheme.cardStroke, lineWidth: 1))
                }
                .padding(12)
            }

        }
        .fullScreenCover(isPresented: $store.showDimOverlay) {
            BlackoutScreenView()
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheetView()
                .environmentObject(store)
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

/// Man hinh den tuyet doi 100% (#000000): khong chu, an thanh Home, khong cham/vuot mo lai.
private struct BlackoutScreenView: View {
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if #unavailable(iOS 16.0) {
                LegacyBlackoutControllerView().ignoresSafeArea()
            }
        }
        .contentShape(Rectangle())
        .allowsHitTesting(true)
        .statusBar(hidden: true)
        .hideSystemOverlaysIfAvailable()
        .interactiveDismissDisabled(true)
    }
}

private extension View {
    @ViewBuilder
    func hideSystemOverlaysIfAvailable() -> some View {
        if #available(iOS 16.0, *) {
            self.persistentSystemOverlays(.hidden)
        } else {
            self
        }
    }
}

/// Ho tro an thanh Home cho iOS 15 (noi chua co .persistentSystemOverlays(.hidden)).
private struct LegacyBlackoutControllerView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> LegacyBlackoutViewController {
        LegacyBlackoutViewController()
    }

    func updateUIViewController(_ uiViewController: LegacyBlackoutViewController, context: Context) {
        uiViewController.setNeedsUpdateOfHomeIndicatorAutoHidden()
        uiViewController.setNeedsStatusBarAppearanceUpdate()
    }
}

private final class LegacyBlackoutViewController: UIViewController {
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsStatusBarAppearanceUpdate()
    }
}
