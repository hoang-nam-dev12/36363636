import Foundation

struct PatchRule: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var bundleID: String
    var relativePath: String
    var replacementFilename: String
    var replacementData: Data

    init(
        id: UUID = UUID(),
        bundleID: String,
        relativePath: String,
        replacementFilename: String,
        replacementData: Data
    ) {
        self.id = id
        self.bundleID = bundleID
        self.relativePath = relativePath
        self.replacementFilename = replacementFilename
        self.replacementData = replacementData
    }

    /// A zero-byte file is a valid replacement; the filename records that the
    /// user explicitly supplied a payload for this path-only draft rule.
    var hasReplacement: Bool {
        !replacementFilename.isEmpty
    }
}

struct PatchDirectory: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var bundleID: String
    var relativePath: String

    init(
        id: UUID = UUID(),
        bundleID: String,
        relativePath: String
    ) {
        self.id = id
        self.bundleID = bundleID
        self.relativePath = relativePath
    }
}


// MARK: - Patch classification

/// Patch category shown by the iOS client. Server-managed packages use the
/// category selected in Patch Cloud; name inference is only a fallback for
/// packages imported manually on the device.
enum PatchType: String, CaseIterable, Identifiable, Sendable {
    case aim = "Aim"
    case visual = "Định vị"
    case mod = "Mod"
    case utility = "Tiện ích"
    case other = "Khác"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .aim: return "AIM"
        case .visual: return "ĐỊNH VỊ"
        case .mod: return "MOD"
        case .utility: return "TIỆN ÍCH"
        case .other: return "KHÁC"
        }
    }

    static func serverCategory(_ raw: String?) -> PatchType? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "aim": return .aim
        case "visual", "esp", "holo": return .visual
        case "mod": return .mod
        case "utility": return .utility
        case "other": return .other
        default: return nil
        }
    }

    static func classify(_ name: String) -> PatchType {
        let normalized = name.folding(options: [.diacriticInsensitive, .caseInsensitive],
                                      locale: .current)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")

        if normalized.range(of: #"\baim\b"#, options: .regularExpression) != nil {
            return .aim
        }
        if normalized.range(of: #"\b(holo|visual|esp|anten|antenna|chams|dinh vi)\b"#, options: .regularExpression) != nil {
            return .visual
        }
        if normalized.range(of: #"\b(utility|tien ich|file goc|goc|backup|restore)\b"#, options: .regularExpression) != nil {
            return .utility
        }
        if normalized.range(of: #"\b(other|khac)\b"#, options: .regularExpression) != nil {
            return .other
        }
        return .mod
    }
}

/// Game/division inferred from the patch name.
enum PatchGame: String, CaseIterable, Identifiable, Sendable {
    case ffth = "FFTH"
    case ffvn = "FFVN"
    case ffm = "FFM"

    var id: String { rawValue }

    static func classify(_ name: String) -> PatchGame? {
        let normalized = name
            .uppercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")

        if normalized.range(of: #"\bFFTH\b"#, options: .regularExpression) != nil {
            return .ffth
        }
        if normalized.range(of: #"\bFFVN\b"#, options: .regularExpression) != nil {
            return .ffvn
        }
        if normalized.range(of: #"\bFFM\b"#, options: .regularExpression) != nil {
            return .ffm
        }
        return nil
    }
}

/// Static classification overrides for `.3105` packages bundled with the app.
enum BundledPatchCatalog {
    struct Metadata: Sendable {
        let game: PatchGame
        let type: PatchType
    }

    private static let byPackageID: [String: Metadata] = [
        // FFTH (com.dts.freefireth)
        "689817b5-2901-4c2e-aa0f-789e1dca7e7b": Metadata(game: .ffth, type: .aim),
        "295080c4-fcca-43f3-8809-5a81cd727621": Metadata(game: .ffth, type: .aim),
        "760eff29-58c0-49b4-91ed-45791398f0e4": Metadata(game: .ffth, type: .aim),
        "44752dc1-6dff-4bdd-9c6e-ac9864e60fd9": Metadata(game: .ffth, type: .aim),
        "551479c2-5c05-46e8-80ce-e02517d12cfe": Metadata(game: .ffth, type: .aim),
        "8c83cf22-fc5e-4a72-b011-5691bd175373": Metadata(game: .ffth, type: .aim),
        "5c5896e9-65c0-40d2-8a31-0857df5c3713": Metadata(game: .ffth, type: .utility),
        "96f63897-f168-41ae-bce0-9f63c3300830": Metadata(game: .ffth, type: .mod),

        // FFVN (com.garena.ffvn)
        "c96f8a61-a2c8-4a02-b421-c99c0a3cc1f4": Metadata(game: .ffvn, type: .aim),
        "54e1a5c4-ef41-441d-8e50-eaff407a354f": Metadata(game: .ffvn, type: .aim),
        "937f36a8-4ece-4dd7-8b1d-6c104aa4fd05": Metadata(game: .ffvn, type: .aim),
        "7163688a-d8ae-45a6-931a-7c2848567baa": Metadata(game: .ffvn, type: .aim),
        "ed6440d7-9493-4d38-9ce6-eb39b1b2a951": Metadata(game: .ffvn, type: .aim),
        "435bfdfa-0261-4ad4-8a74-f17e1ed3a674": Metadata(game: .ffvn, type: .aim),
        "5b55aa72-9b98-4f86-9c9d-84b6b77df62e": Metadata(game: .ffvn, type: .visual),
        "3221ddbc-4b9d-41fb-b1af-a438c49bf36e": Metadata(game: .ffvn, type: .visual),
        "321bbad0-765c-4e89-88a1-4b17c5ef6597": Metadata(game: .ffvn, type: .utility),
        "29062fb2-59e3-4dd0-bb6e-d9ef087f325b": Metadata(game: .ffvn, type: .mod),
        "ad91d6e5-7e19-4a5b-83a3-6fc04b0b736c": Metadata(game: .ffvn, type: .mod)
    ]

    static func metadata(for packageID: UUID) -> Metadata? {
        byPackageID[packageID.uuidString.lowercased()]
    }
}

struct PatchProject: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var bundleIdentifiers: [String]
    var directories: [PatchDirectory]
    var rules: [PatchRule]

    init(
        id: UUID = UUID(),
        name: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        bundleIdentifiers: [String] = [],
        directories: [PatchDirectory] = [],
        rules: [PatchRule]
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.bundleIdentifiers = bundleIdentifiers
        self.directories = directories
        self.rules = rules
    }

    var allBundleIdentifiers: [String] {
        var seen = Set<String>()
        return (bundleIdentifiers + directories.map(\.bundleID) + rules.map(\.bundleID))
            .filter { seen.insert($0).inserted }
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case createdAt
        case updatedAt
        case bundleIdentifiers
        case directories
        case rules
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        bundleIdentifiers = try container.decodeIfPresent(
            [String].self,
            forKey: .bundleIdentifiers
        ) ?? []
        directories = try container.decodeIfPresent(
            [PatchDirectory].self,
            forKey: .directories
        ) ?? []
        rules = try container.decode([PatchRule].self, forKey: .rules)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(bundleIdentifiers, forKey: .bundleIdentifiers)
        try container.encode(directories, forKey: .directories)
        try container.encode(rules, forKey: .rules)
    }
}

struct PatchPackageSummary: Equatable, Identifiable, Sendable {
    var id: UUID { packageID }
    let packageID: UUID
    let schemaVersion: Int
    let isPasswordProtected: Bool
    let keyFingerprint: Data
}

struct EncodedPatchPackage: Sendable {
    let data: Data
    let contentKey: Data
}

struct DecodedPatchPackage: Sendable {
    let project: PatchProject
    let contentKey: Data
}

enum PatchPackageError: Error, Equatable {
    case unsupportedFormat
    case unsupportedVersion
    case invalidPasswordOrCorruptedPackage
    case invalidBundleIdentifier
    case unsafeTargetPath
    case sizeLimitExceeded
    case duplicateTarget
    case invalidProject
    case keychainFailed
    case targetAppUnavailable(String)
    case symbolicLinkUnsupported
    case applyFailed
    case restoreFailed
    case activePatchConflict
    case invalidImportLink
    case remoteImportFailed
}

extension PatchPackageError: LocalizedError {
    var localizationKey: String {
        switch self {
        case .unsupportedFormat: return "patch.error.unsupported_format"
        case .unsupportedVersion: return "patch.error.unsupported_version"
        case .invalidPasswordOrCorruptedPackage: return "patch.error.password_or_corrupt"
        case .invalidBundleIdentifier: return "patch.error.invalid_bundle"
        case .unsafeTargetPath: return "patch.error.unsafe_path"
        case .sizeLimitExceeded: return "patch.error.size_limit"
        case .duplicateTarget: return "patch.error.duplicate_target"
        case .invalidProject: return "patch.error.invalid_project"
        case .keychainFailed: return "patch.error.keychain"
        case .targetAppUnavailable: return "patch.error.app_unavailable"
        case .symbolicLinkUnsupported: return "patch.error.symlink"
        case .applyFailed: return "patch.error.apply"
        case .restoreFailed: return "patch.error.restore"
        case .activePatchConflict: return "patch.error.active_conflict"
        case .invalidImportLink: return "patch.error.invalid_import_link"
        case .remoteImportFailed: return "patch.error.remote_import"
        }
    }

    var errorDescription: String? {
        let message = String(localized: String.LocalizationValue(localizationKey))
        if let localizationArgument {
            return String(format: message, localizationArgument)
        }
        return message
    }

    var localizationArgument: String? {
        if case .targetAppUnavailable(let bundleID) = self {
            return bundleID
        }
        return nil
    }
}

enum PatchPackageLimits {
    static let maximumPathBytes = 4_096
    static let maximumPasswordBytes = 1_024
    static let minimumKDFIterations = 100_000
    static let defaultKDFIterations = 250_000
    static let maximumKDFIterations = 1_000_000
}

enum PatchPathValidator {
    private static let applicationRoot = "/private/var/mobile/Containers/Data/Application"

    static func canonicalBundleIdentifier(_ rawValue: String) throws -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.utf8.count <= 255,
              UUID(uuidString: value) == nil,
              !value.contains("/"),
              !value.contains("\\"),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw PatchPackageError.invalidBundleIdentifier
        }

        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2 else {
            throw PatchPackageError.invalidBundleIdentifier
        }

        for component in components {
            guard !component.isEmpty,
                  component.unicodeScalars.allSatisfy({ scalar in
                      let value = scalar.value
                      return (48...57).contains(value)
                          || (65...90).contains(value)
                          || (97...122).contains(value)
                          || value == 45
                  }),
                  component.first != "-",
                  component.last != "-"
            else {
                throw PatchPackageError.invalidBundleIdentifier
            }
        }
        return value
    }

    static func canonicalRelativePath(_ rawValue: String) throws -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.utf8.count <= PatchPackageLimits.maximumPathBytes,
              !value.hasPrefix("/"),
              !value.contains("\\"),
              !value.contains("//"),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw PatchPackageError.unsafeTargetPath
        }

        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw PatchPackageError.unsafeTargetPath
        }
        return components.joined(separator: "/")
    }

    static func resolveTargetURL(
        bundleID: String,
        relativePath: String,
        containerRoot: URL
    ) throws -> URL {
        _ = try canonicalBundleIdentifier(bundleID)
        let path = try canonicalRelativePath(relativePath)
        let root = canonicalFileURL(containerRoot)

        guard root.deletingLastPathComponent().path == applicationRoot,
              UUID(uuidString: root.lastPathComponent) != nil
        else {
            throw PatchPackageError.unsafeTargetPath
        }

        return try resolveContainedTargetURL(relativePath: path, containerRoot: root)
    }

    static func resolveContainedTargetURL(relativePath: String, containerRoot: URL) throws -> URL {
        let path = try canonicalRelativePath(relativePath)
        let root = canonicalFileURL(containerRoot)
        let target = root.appendingPathComponent(path, isDirectory: false).standardizedFileURL
        guard target.path.hasPrefix(root.path + "/") else {
            throw PatchPackageError.unsafeTargetPath
        }
        return target
    }

    static func canonicalFileURL(_ url: URL) -> URL {
        var path = url.standardizedFileURL.path
        if path == "/var" || path.hasPrefix("/var/") {
            path = "/private" + path
        }
        return URL(fileURLWithPath: path, isDirectory: url.hasDirectoryPath).standardizedFileURL
    }
}
