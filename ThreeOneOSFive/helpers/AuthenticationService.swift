import CryptoKit
import Foundation
import Security

actor AuthenticationService {
    static let shared = AuthenticationService()

    struct Session: Codable, Equatable {
        let token: String
        let expiresAt: Int
        let licenseFingerprint: String
        let response: ClientAuthenticationResponse

        var isReusable: Bool { expiresAt > Int(Date().timeIntervalSince1970) + 60 }
    }

    private let keychainService = "com.apple.mobile.MobileHouseArrest.client-session.v1"
    private let keychainAccount = "current"
    private var cachedSession: Session?
    private var inFlight: Task<Session, Error>?

    func authenticateWithSDK(force: Bool = false) async throws -> Session {
        guard await NetworkInterceptionGuard.shared.evaluate() else {
            throw ClientAPIError.networkInterceptionDetected
        }
        if !force, let cachedSession, cachedSession.isReusable {
            return cachedSession
        }
        if let inFlight {
            return try await inFlight.value
        }

        let task = Task<Session, Error> {
            let token = Self.configuredToken()
            guard !token.isEmpty, token != "YOUR_AUTHTOOL_TOKEN" else {
                throw ClientAPIError.invalidConfiguration
            }

            let result = try await Self.presentPaidViaAuthTool(token: token)
            guard result.isActivated else {
                throw ClientAPIError.licenseInvalid("Key không hợp lệ hoặc chưa được kích hoạt.")
            }

            let parsedExpiry = Self.parseExpiry(raw: result.expiredAt, local: result.expiredAtLocal)
            let now = Int(Date().timeIntervalSince1970)
            if let expiresAt = parsedExpiry.expiresAt, !parsedExpiry.lifetime, expiresAt <= now {
                throw ClientAPIError.licenseInvalid("Key đã hết hạn.")
            }

            let sessionTTL: Int = 12 * 3600
            let sessionExpiresAt: Int
            if let expiresAt = parsedExpiry.expiresAt, !parsedExpiry.lifetime {
                sessionExpiresAt = min(expiresAt, now + sessionTTL)
            } else {
                sessionExpiresAt = now + sessionTTL
            }

            let packageTitle = result.packageName.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = ClientLicenseSummary(
                expiresAt: parsedExpiry.expiresAt,
                lifetime: parsedExpiry.lifetime,
                appName: packageTitle.isEmpty ? "Zypher Cheat • Loader" : packageTitle,
                note: result.udid.isEmpty ? nil : "UDID: \(result.udid)",
                expiryDisplay: parsedExpiry.display
            )
            let response = ClientAuthenticationResponse(
                success: true,
                session: result.key.isEmpty ? Self.nonce() : result.key,
                sessionExpiresAt: sessionExpiresAt,
                device: .init(authorized: true, id: result.udid),
                license: summary,
                features: .init(repository: true, patches: true)
            )
            let fingerprint = Self.sha256(result.key.isEmpty ? result.udid : result.key)
            return Session(
                token: response.session,
                expiresAt: sessionExpiresAt,
                licenseFingerprint: fingerprint,
                response: response
            )
        }

        inFlight = task
        do {
            let session = try await task.value
            inFlight = nil
            cachedSession = session
            try store(session)
            return session
        } catch {
            inFlight = nil
            throw error
        }
    }

    func clearSession() {
        inFlight?.cancel()
        inFlight = nil
        cachedSession = nil
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func configuredToken() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "AuthToolToken") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func presentPaidViaAuthTool(token: String) async throws -> AuthToolResult {
        try await withCheckedThrowingContinuation { continuation in
            AuthToolBridge.presentPaidFlow(withToken: token, language: "vi") { result, error in
                if let error {
                    continuation.resume(throwing: ClientAPIError.licenseInvalid(error.localizedDescription))
                } else if let result {
                    continuation.resume(returning: result)
                } else {
                    continuation.resume(throwing: ClientAPIError.invalidResponse)
                }
            }
        }
    }

    private static func parseExpiry(raw: String, local: String) -> (expiresAt: Int?, lifetime: Bool, display: String?) {
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLocal = local.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = [trimmedRaw, trimmedLocal].joined(separator: " ").lowercased()

        if combined.contains("lifetime") ||
           combined.contains("vĩnh viễn") ||
           combined.contains("vinh vien") ||
           combined.contains("forever") ||
           combined.contains("unlimited") {
            return (nil, true, "Vĩnh viễn")
        }

        if let number = Double(trimmedRaw), number > 0 {
            let seconds = number > 10_000_000_000 ? Int(number / 1000.0) : Int(number)
            return (seconds, false, trimmedLocal.isEmpty ? nil : trimmedLocal)
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmedRaw) {
            return (Int(date.timeIntervalSince1970), false, trimmedLocal.isEmpty ? nil : trimmedLocal)
        }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmedRaw) {
            return (Int(date.timeIntervalSince1970), false, trimmedLocal.isEmpty ? nil : trimmedLocal)
        }

        let patterns = [
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm:ss",
            "dd/MM/yyyy HH:mm:ss",
            "HH:mm - dd/MM/yyyy",
            "dd/MM/yyyy",
            "yyyy-MM-dd"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for candidate in [trimmedRaw, trimmedLocal] where !candidate.isEmpty {
            for pattern in patterns {
                formatter.dateFormat = pattern
                if let date = formatter.date(from: candidate) {
                    return (Int(date.timeIntervalSince1970), false, trimmedLocal.isEmpty ? candidate : trimmedLocal)
                }
            }
        }

        if !trimmedLocal.isEmpty {
            return (nil, false, trimmedLocal)
        }
        if !trimmedRaw.isEmpty {
            return (nil, false, trimmedRaw)
        }
        return (nil, true, "Đã kích hoạt")
    }

    private func store(_ session: Session) throws {
        let data = try JSONEncoder().encode(session)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let result = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            var insert = base
            attributes.forEach { insert[$0.key] = $0.value }
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else {
                throw ClientAPIError.invalidConfiguration
            }
        } else if result != errSecSuccess {
            throw ClientAPIError.invalidConfiguration
        }
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func nonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = bytes.withUnsafeMutableBytes { pointer in
            SecRandomCopyBytes(kSecRandomDefault, pointer.count, pointer.baseAddress!)
        }
        if status != errSecSuccess { return UUID().uuidString.replacingOccurrences(of: "-", with: "") }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
