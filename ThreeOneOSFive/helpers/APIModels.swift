import Foundation

enum ClientAPIError: Error, LocalizedError {
    case invalidConfiguration
    case invalidResponse
    case networkInterceptionDetected
    case server(code: String, message: String)
    case networkUnavailable
    case licenseInvalid(String)
    case sessionExpired

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "Ứng dụng chưa cấu hình AuthToolToken."
        case .invalidResponse: return "Máy chủ authtool.app trả về dữ liệu không hợp lệ."
        case .networkInterceptionDetected: return "Đã phát hiện Proxy/VPN có thể chặn request API."
        case let .server(_, message), let .licenseInvalid(message): return message
        case .networkUnavailable: return "Không thể kết nối máy chủ authtool.app."
        case .sessionExpired: return "Phiên xác thực đã hết hạn."
        }
    }
}

struct ClientLicenseSummary: Codable, Equatable, Sendable {
    let expiresAt: Int?
    let lifetime: Bool
    let appName: String
    let note: String?
    let expiryDisplay: String?

    init(
        expiresAt: Int?,
        lifetime: Bool,
        appName: String,
        note: String? = nil,
        expiryDisplay: String? = nil
    ) {
        self.expiresAt = expiresAt
        self.lifetime = lifetime
        self.appName = appName
        self.note = note
        self.expiryDisplay = expiryDisplay
    }
}

struct ClientAuthenticationResponse: Codable, Equatable, Sendable {
    struct Device: Codable, Equatable, Sendable {
        let authorized: Bool
        let id: String
    }

    struct Features: Codable, Equatable, Sendable {
        let repository: Bool
        let patches: Bool
    }

    let success: Bool
    let session: String
    let sessionExpiresAt: Int
    let device: Device
    let license: ClientLicenseSummary
    let features: Features
}
