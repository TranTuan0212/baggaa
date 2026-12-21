import CryptoKit
import Foundation
import Security

/// Lop bao ve chay nen & ky HMAC dong cho iOS (ket hop loi C an symbol lvcore_ios.c + TLS Root CA Pinning).
enum AppSecurityGuard {
    struct SignedHeaders {
        let ts: String
        let nonce: String
        let sig: String
    }

    private static let clockLock = NSLock()
    private static var serverClockOffsetMs: Int64 = 0

    static let pinnedSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        // Bo qua HTTP proxy he thong de chong bat goi MITM (Charles/Proxyman/HTTP Catcher).
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg, delegate: PinnedSessionDelegate(), delegateQueue: nil)
    }()

    static func armRuntimeProtection() {
        lv_sec_deny_attach()
    }

    static var apiBaseUrl: String {
        var buf = [CChar](repeating: 0, count: 128)
        lv_sec_get_url(&buf, buf.count)
        return String(cString: buf)
    }

    static var isTampered: Bool {
        let bid = Bundle.main.bundleIdentifier ?? ""
        return lv_sec_check_integrity(bid) != 0
    }

    static func syncServerClock(_ serverTimeMs: Int64) {
        guard serverTimeMs > 1_700_000_000_000 else { return }
        let localMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        clockLock.lock()
        serverClockOffsetMs = serverTimeMs - localMs
        clockLock.unlock()
    }

    static func signRequest(method: String, path: String, deviceId: String, body: Data?) -> SignedHeaders {
        clockLock.lock()
        let offset = serverClockOffsetMs
        clockLock.unlock()

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0) + offset
        let ts = String(nowMs)
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24)
        let bid = Bundle.main.bundleIdentifier ?? ""
        let cleanPath = path.components(separatedBy: "?").first ?? path

        var outHex = [CChar](repeating: 0, count: 65)
        let ok: Int32 = (body ?? Data()).withUnsafeBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
            return lv_sec_sign_hmac(
                method.uppercased(),
                cleanPath,
                ts,
                String(nonce),
                deviceId,
                bid,
                ptr,
                rawBuf.count,
                &outHex
            )
        }
        let sig = (ok != 0) ? String(cString: outHex) : ""
        return SignedHeaders(ts: ts, nonce: String(nonce), sig: sig)
    }
}

/// Ghim chung chi Root CA DER SHA-256 (ISRG Root X1/X2 + Root YE + du phong USERTrust/GTS -> han toi 2035)
/// de chan 100% chung chi CA gia do Charles / Burp / Proxyman / HTTP Catcher cai vao may.
private final class PinnedSessionDelegate: NSObject, URLSessionDelegate {
    private let pinnedRootDerSha256: Set<String> = [
        "96bcec06264976f37460779acf28c5a7cfe8a3c0aae11a8ffcee05c0bddf08c6", // ISRG Root X1 (2035)
        "69729b8e15a86efc177a57afb7171dfc64add28c2fca8cf1507e34453ccb1470", // ISRG Root X2 self-signed (2040)
        "ee5f7abd6981bb0255632cd8f49283451b4b18844d12040b44ee00f07b8fe2c6", // ISRG Root X2 cross-signed (2032)
        "0fc0901cca2bae9e9fdbb02d50d02f1094f7b36672086991b9e897626dc485f0", // ISRG Root YE (2032)
        "e793c9b02fd8aa13e21c31228accb08119643b749c898964b1746d46c3d4cbd2", // USERTrust RSA (backup)
        "4ff460d54b9c86dabfbcfc5712e0400d2bed3fbc4d4fbdaa86e06adcd2a9ad7a", // USERTrust ECC (backup)
        "d947432abde7b7fa90fc2e6b59101b1280e0e1c7e4e40fa3c6887fff57a7f4cf"  // GTS Root R1 (backup)
    ]

    private let pinnedHostSuffix: String = {
        URL(string: AppSecurityGuard.apiBaseUrl)?.host?.lowercased() ?? ""
    }()

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host.lowercased()
        let shouldPin = !pinnedHostSuffix.isEmpty && (host == pinnedHostSuffix || host.hasSuffix("." + pinnedHostSuffix))

        var evalErr: CFError?
        guard SecTrustEvaluateWithError(trust, &evalErr) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        if !shouldPin {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], !chain.isEmpty else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        for cert in chain {
            let der = SecCertificateCopyData(cert) as Data
            let digest = SHA256.hash(data: der)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            if pinnedRootDerSha256.contains(hex) {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }

        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
