import SwiftUI

struct LoginView: View {
    @EnvironmentObject var store: SessionStore
    @State private var usernameInput = ""
    @State private var passwordInput = ""
    @State private var showPassword = false

    var body: some View {
        ZStack {
            LVTheme.screenGradient.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    Spacer(minLength: 36)
                    LVBrandMark(size: 62)
                    VStack(spacing: 4) {
                        Text("LiveView")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(LVTheme.textPrimary)
                        Text("Phát trực tiếp HD · Âm thanh rõ nét · Đồng bộ tức thì")
                            .font(.system(size: 13))
                            .foregroundColor(LVTheme.textSecondary)
                            .multilineTextAlignment(.center)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("ĐĂNG NHẬP")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(LVTheme.textMuted)
                            .tracking(1)

                        TextField("Tên đăng nhập", text: $usernameInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(13)
                            .background(LVTheme.panelBg)
                            .foregroundColor(LVTheme.textPrimary)
                            .cornerRadius(11)
                            .overlay(RoundedRectangle(cornerRadius: 11).stroke(LVTheme.cardStroke, lineWidth: 1))

                        HStack {
                            Group {
                                if showPassword {
                                    TextField("Mật khẩu", text: $passwordInput)
                                } else {
                                    SecureField("Mật khẩu", text: $passwordInput)
                                }
                            }
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundColor(LVTheme.textPrimary)

                            Button(showPassword ? "Ẩn" : "Hiện") {
                                showPassword.toggle()
                            }
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Color(hex: 0x79C4FF))
                        }
                        .padding(13)
                        .background(LVTheme.panelBg)
                        .cornerRadius(11)
                        .overlay(RoundedRectangle(cornerRadius: 11).stroke(LVTheme.cardStroke, lineWidth: 1))

                        Button {
                            Task { await store.login(user: usernameInput, password: passwordInput) }
                        } label: {
                            HStack {
                                if store.isCheckingSession {
                                    ProgressView().tint(.white)
                                }
                                Text(store.isCheckingSession ? "Đang xác thực…" : "Đăng nhập")
                                    .font(.system(size: 15, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(LVTheme.primaryGradient)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                        }
                        .disabled(store.isCheckingSession)

                        if !store.loginError.isEmpty {
                            Text(store.loginError)
                                .font(.system(size: 12.5))
                                .foregroundColor(Color(hex: 0xFF99A6))
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(LVTheme.dangerBg)
                                .cornerRadius(10)
                        }
                    }
                    .padding(18)
                    .background(LVTheme.cardBg)
                    .cornerRadius(16)
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(LVTheme.cardStroke, lineWidth: 1))
                    .padding(.horizontal, 16)

                    Text("Thiết bị: \(KeychainDeviceId.deviceModel) · ID: \(KeychainDeviceId.shortId)")
                        .font(.system(size: 11.5))
                        .foregroundColor(LVTheme.textMuted)
                }
                .padding(.bottom, 30)
            }
        }
    }
}
