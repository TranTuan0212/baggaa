# LiveView iOS — Bản Thu Native (`.ipa`)

Dự án SwiftUI + LiveKit Swift SDK (`com.liveview.stream`) dùng làm **Bản Thu iOS** (kết nối cố định tới `https://api.161.248.146.74.sslip.io`, ghim slot cố định theo Keychain ID, mic thu rõ, chế độ chờ mát máy, màn hình tối, nhận rung `R1`/`R2` & độ sáng từ xa, SSE tức thì chống bẻ khóa).

> **Lưu ý về Bản Xem iOS:** Không cần cài `.ipa` — mở `https://api.161.248.146.74.sslip.io` bằng **Safari** → bấm **Chia sẻ (↑) → Thêm vào Màn hình chính** để dùng ngay bản Xem iOS không bao giờ hết hạn 7 ngày.

## Cách xuất file `LiveView-iOS.ipa`

### Cách 1: Dùng GitHub Actions miễn phí (KHÔNG cần máy Mac)
1. Đẩy thư mục dự án (gồm `ios-client/` và `.github/workflows/build-ios.yml`) lên một **repo GitHub Private**.
2. Vào tab **Actions** → chọn workflow **Build LiveView iOS IPA** → bấm **Run workflow**.
3. Sau ~4–6 phút, tải artifact **`LiveView-iOS-IPA`** về sẽ có ngay file **`LiveView-iOS.ipa`**.
4. Vào trang Web Admin (`https://api.161.248.146.74.sslip.io`) → tab **⬇ Tải App** → upload trực tiếp `LiveView-iOS.ipa` lên VPS.

### Cách 2: Build trên máy Mac có Xcode 15+
```bash
brew install xcodegen
cd ios-client
xcodegen generate
open LiveView.xcodeproj
```
Chọn **Product → Archive** (hoặc dùng lệnh `xcodebuild` trong `.github/workflows/build-ios.yml`) để xuất `LiveView-iOS.ipa`.

## Cài đặt `.ipa` lên iPhone / iPad
- **TrollStore** (vĩnh viễn, không cần ký lại), **ESign / Scarlet / GBox** (chứng chỉ doanh nghiệp/cá nhân), hoặc **Sideloadly / AltStore**.
